import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Bounded control-file observations, not repository authority or an atomic Git
/// snapshot. The session retains/validates its claimed native read lease around
/// this synchronous worker and invokes it off MainActor. No pathname opens a root.
/// Index-format/config semantics, recursive refs and working-file currentness are
/// separate checks; equality alone must never authorize a mutation or mean Clean.
struct NativeGitRepositoryControls: Equatable, Sendable {
    enum Failure: Error, Equatable {
        case notRepository, linkedWorktreeGitfile, unsupportedLayout, changed, unavailable, tooLarge
    }

    private struct Observation: Equatable, Sendable {
        let metadata: ProjectContentMetadata?
        let digest: Data?
        let directoryPolicy: DirectoryPolicy?
        init(metadata: ProjectContentMetadata?, digest: Data?, directoryPolicy: DirectoryPolicy? = nil) {
            self.metadata = metadata; self.digest = digest; self.directoryPolicy = directoryPolicy
        }
    }

    private struct DirectoryPolicy: Equatable, Sendable {
        let identity: ProjectDescriptorIdentity
        let mode: mode_t
        let user: uid_t
        let group: gid_t
        let flags: UInt32

        init(_ fd: Int32) throws {
            var value = stat()
            guard fstat(fd, &value) == 0 else { throw Failure.unavailable }
            identity = try ProjectDescriptorIdentity(metadata: value)
            guard identity.isDirectory else { throw Failure.changed }
            mode = value.st_mode; user = value.st_uid; group = value.st_gid; flags = value.st_flags
        }
    }

    /// Separates immutable controls from the exact directory metadata footprint
    /// of index.lock creation and additive object fanout installation. It is
    /// observation only, not permission to create/remove any entry. The native
    /// transaction must separately retain its lock/object receipts and recheck
    /// their linkage. All other controls, including original index, stay exact.
    struct IndexMutationBaseline: Equatable, Sendable {
        fileprivate let value: NativeGitRepositoryControls
    }

    func indexMutationBaseline() throws -> IndexMutationBaseline {
        var projected = observations
        for path in [".git", "objects"] {
            guard let original = projected[path], let policy = original.directoryPolicy,
                  original.metadata?.identity == policy.identity else { throw Failure.changed }
            // Keep identity, permissions/ownership and flags. These two native
            // writes legitimately change directory size/link count/timestamps.
            projected[path] = Observation(metadata: nil, digest: nil, directoryPolicy: policy)
        }
        return IndexMutationBaseline(value: Self(observations: projected))
    }

    struct Capture: Sendable {
        let controls: NativeGitRepositoryControls
        /// Same descriptor read as the fingerprint, never a second pathname open.
        let indexBytes: Data?
        var indexIdentity: ProjectDescriptorIdentity? { controls.observations["index"]?.metadata?.identity }
        var objectsIdentity: ProjectDescriptorIdentity? { controls.observations["objects"]?.metadata?.identity }
        var gitIdentity: ProjectDescriptorIdentity? { controls.observations[".git"]?.metadata?.identity }
    }

    var indexSHA256: Data? { observations["index"]?.digest }
    var hasWorktreeRegistry: Bool { observations["worktrees"]?.metadata != nil }

    /// A linked index.lock changes only its bounded worktree registry. Every
    /// other repository control must remain identical across that acquisition.
    func matchesOutsideWorktreeRegistry(_ other: Self) -> Bool {
        observations.filter { $0.key != "worktrees" } == other.observations.filter { $0.key != "worktrees" }
    }

    private let observations: [String: Observation]

    /// `check` must enforce the operation's original deadline and cancellation.
    /// The caller must keep the borrowed descriptor and its lease alive until this
    /// call returns, including when a filesystem syscall delays cancellation.
    static func capture(root: Int32, expectedRoot: ProjectFileIdentity,
                        budget: ProjectResourceBudget,
                        layout: NativeGitRepositoryLayout? = nil,
                        check: () throws -> Void) throws -> Self {
        try captureIncludingIndex(root: root, expectedRoot: expectedRoot, budget: budget,
                                  collectIndex: false, layout: layout, check: check).controls
    }

    static func captureIncludingIndex(root: Int32, expectedRoot: ProjectFileIdentity,
                                      budget: ProjectResourceBudget, collectIndex: Bool = true,
                                      layout: NativeGitRepositoryLayout? = nil,
                                      check: () throws -> Void) throws -> Capture {
        try withoutActuallyEscaping(check) { synchronousCheck in
            let worker = Worker(root: root, expectedRoot: expectedRoot, budget: budget,
                                collectIndex: collectIndex, layout: layout, check: synchronousCheck)
            return try worker.capture()
        }
    }

    private struct Worker {
        let root: Int32
        let expectedRoot: ProjectFileIdentity
        let budget: ProjectResourceBudget
        let collectIndex: Bool
        let layout: NativeGitRepositoryLayout?
        let check: () throws -> Void

        func capture() throws -> Capture {
            try check()
            let originalRoot = try metadata(root)
            guard originalRoot.identity.isDirectory,
                  originalRoot.identity.fileIdentity == expectedRoot else { throw Failure.changed }
            try available(originalRoot)
            guard let git = try metadata(".git", in: root) else { throw Failure.notRepository }
            let normal: Descriptor?
            if let layout {
                try layout.revalidate()
                guard try isLinkedWorktreeGitfile(git, rootDevice: originalRoot.identity.device) else { throw Failure.changed }
                normal = nil
            } else {
                if try isLinkedWorktreeGitfile(git, rootDevice: originalRoot.identity.device) {
                    throw Failure.linkedWorktreeGitfile
                }
                try directory(git, device: originalRoot.identity.device)
                let opened = try Descriptor(parent: root, name: ".git", directory: true, budget: budget)
                guard try metadata(opened.fd) == git else { throw Failure.changed }
                normal = opened
            }
            guard let admin = normal?.fd ?? layout?.gitDescriptor else { throw Failure.changed }
            defer { withExtendedLifetime(normal) {} }
            let common = layout?.commonDescriptor ?? admin
            let adminMetadata = try metadata(admin)
            let commonMetadata = try metadata(common)
            var results: [String: Observation] = [
                "": Observation(metadata: originalRoot, digest: nil),
                ".git": Observation(metadata: adminMetadata, digest: nil, directoryPolicy: try DirectoryPolicy(admin)),
            ]

            let forbidden = ["commondir", "gitdir", "config.worktree", "shallow",
                             "modules", "info/grafts", "info/sparse-checkout",
                             "objects/info/alternates", "objects/info/http-alternates", "refs/replace"]
            for path in forbidden {
                let value = try observe(path, in: common, device: git.identity.device, kind: .absent)
                results[path] = value
            }
            if layout != nil {
                results["gitfile"] = Observation(metadata: git, digest: nil)
                results["common"] = Observation(metadata: commonMetadata, digest: nil)
                results["common/HEAD"] = try observe("HEAD", in: common, device: git.identity.device,
                    kind: .file(limit: 4096, required: true))
                for path in ["commondir", "gitdir"] {
                    results["local/" + path] = try observe(path, in: admin, device: git.identity.device,
                        kind: .file(limit: 4096, required: true))
                }
                for path in ["config", "config.worktree", "objects", "refs/heads", "refs/tags", "refs/remotes",
                             "packed-refs", "shallow", "info/sparse-checkout", "info/grafts"] {
                    results["local/" + path] = try observe(path, in: admin, device: git.identity.device, kind: .absent)
                }
            }
            let registry: Data?
            do { registry = try NativeGitWorktreeRegistry.capture(git: common, budget: budget, excluding: layout?.entry, check: check) }
            catch NativeGitWorktreeRegistry.Failure.unsupported { throw Failure.unsupportedLayout }
            catch NativeGitWorktreeRegistry.Failure.changed { throw Failure.changed }
            catch NativeGitWorktreeRegistry.Failure.tooLarge { throw Failure.tooLarge }
            results["worktrees"] = Observation(metadata: try metadata("worktrees", in: common), digest: registry)
            for path in ["objects", "refs"] {
                results[path] = try observe(path, in: common, device: git.identity.device, kind: .directory(required: true))
            }
            for path in ["info", "objects/info", "objects/pack", "refs/heads", "refs/tags", "refs/remotes"] {
                results[path] = try observe(path, in: common, device: git.identity.device, kind: .directory(required: false))
            }
            var indexBytes: Data?
            for (path, limit, required) in [("config", 1_048_576, true), ("HEAD", 4_096, true),
                                            ("index", 64 * 1_048_576, false), ("packed-refs", 8 * 1_048_576, false)] {
                let parent = path == "HEAD" || path == "index" ? admin : common
                results[path] = try observe(path, in: parent, device: git.identity.device,
                                            kind: .file(limit: limit, required: required),
                                            collect: path == "index" && collectIndex ? { indexBytes = $0 } : nil)
            }
            try check()
            try layout?.revalidate()
            guard try metadata(root) == originalRoot,
                  try metadata(".git", in: root) == git,
                  try metadata(admin) == adminMetadata,
                  try metadata(common) == commonMetadata else { throw Failure.changed }
            return Capture(controls: NativeGitRepositoryControls(observations: results), indexBytes: indexBytes)
        }

        enum Kind { case absent, directory(required: Bool), file(limit: Int, required: Bool) }

        /// Git worktree entries use a small `.git` file that names separate
        /// shared metadata. Classify that boundary without opening the named
        /// target or extending this project's repository authority.
        func isLinkedWorktreeGitfile(_ value: ProjectContentMetadata, rootDevice: dev_t) throws -> Bool {
            let limit = 4_096
            guard value.identity.fileType == mode_t(S_IFREG), value.identity.device == rootDevice,
                  value.linkCount == 1, value.byteCount > 8, value.byteCount <= limit else { return false }
            let opened = try Descriptor(parent: root, name: ".git", directory: false, budget: budget)
            guard try metadata(opened.fd) == value else { throw Failure.changed }
            var bytes = [UInt8](repeating: 0, count: Int(value.byteCount))
            let count = bytes.count
            let amount = bytes.withUnsafeMutableBytes {
                Darwin.pread(opened.fd, $0.baseAddress, count, 0)
            }
            guard amount == count, try metadata(opened.fd) == value else { throw Failure.changed }
            try check()
            let prefix = Array("gitdir: ".utf8)
            guard bytes.starts(with: prefix), bytes.last == 10 else { return false }
            let target = bytes.dropFirst(prefix.count).dropLast()
            return !target.isEmpty && !target.contains(0) && !target.contains(10)
        }

        func observe(_ path: String, in git: Int32, device: dev_t, kind: Kind, collect: ((Data) -> Void)? = nil) throws -> Observation {
            try check()
            // All components are fixed native literals above, never user/model input.
            let components = path.split(separator: "/").map(String.init)
            var parents: [(Int32, String, ProjectContentMetadata, Descriptor)] = []
            var parent = git
            for component in components.dropLast() {
                guard let linked = try metadata(component, in: parent) else {
                    return try missing(kind)
                }
                try directory(linked, device: device)
                let opened = try Descriptor(parent: parent, name: component, directory: true, budget: budget)
                guard try metadata(opened.fd) == linked else { throw Failure.changed }
                parents.append((parent, component, linked, opened))
                parent = opened.fd
            }
            let name = components.last!
            guard let linked = try metadata(name, in: parent) else { return try missing(kind) }
            var digest: Data?
            var directoryPolicy: DirectoryPolicy?
            switch kind {
            case .absent: throw Failure.unsupportedLayout
            case .directory:
                try directory(linked, device: device)
                let opened = try Descriptor(parent: parent, name: name, directory: true, budget: budget)
                guard try metadata(opened.fd) == linked else { throw Failure.changed }
                directoryPolicy = try DirectoryPolicy(opened.fd)
            case .file(let limit, _):
                try available(linked)
                guard linked.identity.fileType == mode_t(S_IFREG), linked.identity.device == device,
                      linked.linkCount == 1 else { throw Failure.unsupportedLayout }
                guard linked.byteCount >= 0, linked.byteCount <= limit else { throw Failure.tooLarge }
                let opened = try Descriptor(parent: parent, name: name, directory: false, budget: budget)
                guard try metadata(opened.fd) == linked else { throw Failure.changed }
                var hash = SHA256()
                var collected = Data()
                var offset = 0
                var bytes = [UInt8](repeating: 0, count: 65_536)
                while true {
                    try check()
                    let count = min(bytes.count, limit + 1 - offset)
                    let amount = bytes.withUnsafeMutableBytes {
                        Darwin.pread(opened.fd, $0.baseAddress, count, off_t(offset))
                    }
                    guard amount >= 0 else { throw Failure.unavailable }
                    try check()
                    if amount == 0 { break }
                    offset += amount
                    guard offset <= limit else { throw Failure.tooLarge }
                    let chunk = bytes.withUnsafeBytes { Data($0.prefix(amount)) }
                    hash.update(data: chunk)
                    if collect != nil { collected.append(chunk) }
                }
                guard offset == linked.byteCount, try metadata(opened.fd) == linked else { throw Failure.changed }
                digest = Data(hash.finalize())
                collect?(collected)
            }
            try check()
            guard try metadata(name, in: parent) == linked else { throw Failure.changed }
            for (ancestor, component, original, held) in parents {
                guard try metadata(component, in: ancestor) == original,
                      try metadata(held.fd) == original else { throw Failure.changed }
            }
            return Observation(metadata: linked, digest: digest, directoryPolicy: directoryPolicy)
        }

        func missing(_ kind: Kind, collect: ((Data) -> Void)? = nil) throws -> Observation {
            switch kind {
            case .directory(required: true), .file(_, required: true): throw Failure.unsupportedLayout
            default: return Observation(metadata: nil, digest: nil)
            }
        }

        func directory(_ value: ProjectContentMetadata, device: dev_t) throws {
            try available(value)
            guard value.identity.isDirectory, value.identity.device == device else { throw Failure.unsupportedLayout }
        }

        func available(_ value: ProjectContentMetadata) throws {
            guard value.flags & UInt32(SF_DATALESS) == 0 else { throw Failure.unavailable }
        }

        func metadata(_ fd: Int32) throws -> ProjectContentMetadata {
            var value = Darwin.stat()
            guard Darwin.fstat(fd, &value) == 0 else { throw Failure.unavailable }
            return try ProjectContentMetadata(value)
        }

        func metadata(_ name: String, in fd: Int32) throws -> ProjectContentMetadata? {
            var value = Darwin.stat()
            guard Darwin.fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return nil }
                throw Failure.unavailable
            }
            return try ProjectContentMetadata(value)
        }
    }

    /// Close and budget release are paired even on failed opens or cancellation.
    private final class Descriptor {
        let fd: Int32
        let reservation: ProjectResourceBudget.Reservation
        init(parent: Int32, name: String, directory: Bool, budget: ProjectResourceBudget) throws {
            reservation = try budget.reserve([.init(.fileDescriptor)])
            let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (directory ? O_DIRECTORY : 0)
            fd = Darwin.openat(parent, name, flags)
            guard fd >= 0 else {
                reservation.release()
                throw Failure.changed
            }
        }
        deinit { Darwin.close(fd); reservation.release() }
    }
}
