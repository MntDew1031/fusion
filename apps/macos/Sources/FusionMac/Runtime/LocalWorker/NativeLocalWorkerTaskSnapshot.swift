import Darwin
import Foundation

/// Creates one app-private, independently writable checkout for a Local Worker
/// task. This is intentionally a filesystem snapshot rather than `git worktree
/// add`: a Git worktree writes common metadata in the selected checkout's `.git`
/// directory, which violates the worker guarantee that the source checkout is
/// never mutated.
///
/// The caller supplies a fresh, retained project-read lease and an already
/// validated Fusion-private parent. This value does not mint project authority;
/// it only copies a source that the caller has already authorized. A linked
/// source worktree is rejected because copying its `.git` indirection file could
/// direct later Git writes back into the source repository's common directory.
enum NativeLocalWorkerTaskSnapshot {
    enum Failure: Error, Equatable, Sendable {
        case invalidSource
        case unsupportedLinkedCheckout
        case invalidPrivateRoot
        case overlappingRoots
        case destinationExists
        case copyFailed
        case sourceChanged
        case invalidSnapshot
    }

    /// A durable inode witness for a task-private artifact. This is comparison
    /// data only: it never opens a path or grants source-project access.
    struct Identity: Codable, Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let generation: UInt32
        let mode: mode_t
        let owner: uid_t
        let links: nlink_t
        let flags: UInt32

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            generation = value.st_gen
            mode = value.st_mode
            owner = value.st_uid
            links = value.st_nlink
            flags = value.st_flags
        }

        init(device: dev_t, inode: ino_t, generation: UInt32, mode: mode_t,
             owner: uid_t, links: nlink_t, flags: UInt32) {
            self.device = device
            self.inode = inode
            self.generation = generation
            self.mode = mode
            self.owner = owner
            self.links = links
            self.flags = flags
        }

        func validatesPrivateDirectory() -> Bool {
            mode & S_IFMT == S_IFDIR && owner == getuid() && links > 0 &&
                mode & 0o077 == 0 && flags == 0
        }

        func validatesPrivateRegularFile() -> Bool {
            mode & S_IFMT == S_IFREG && owner == getuid() && links == 1 && flags == 0
        }

        /// Directory link counts change when Fusion creates or retires a
        /// task-owned child. Retained parent validation therefore compares its
        /// stable object identity and security metadata separately from that
        /// expected bookkeeping count.
        func matchesDirectoryAnchor(_ other: Identity) -> Bool {
            device == other.device && inode == other.inode && generation == other.generation &&
                mode == other.mode && owner == other.owner && flags == other.flags
        }
    }

    struct Snapshot: Sendable, Equatable {
        let taskID: UUID
        let root: URL
        let rootIdentity: Identity
        let gitIdentity: Identity
        let headIdentity: Identity

        init(taskID: UUID, root: URL, rootIdentity: Identity, gitIdentity: Identity,
             headIdentity: Identity) {
            self.taskID = taskID
            self.root = root
            self.rootIdentity = rootIdentity
            self.gitIdentity = gitIdentity
            self.headIdentity = headIdentity
        }

        /// Recheck only stable path anchors. Git deliberately changes entries
        /// within `.git` after the task branch is created, so callers capture
        /// command evidence rather than treating this as a whole-tree seal.
        func validate() throws {
            guard try NativeLocalWorkerTaskSnapshot.directoryIdentity(root, privateToUser: true) == rootIdentity,
                  try NativeLocalWorkerTaskSnapshot.directoryIdentity(root.appendingPathComponent(".git", isDirectory: true), privateToUser: true) == gitIdentity,
                  try NativeLocalWorkerTaskSnapshot.regularIdentity(root.appendingPathComponent(".git/HEAD")) == headIdentity else {
                throw Failure.invalidSnapshot
            }
        }

        /// Git changes `HEAD` while creating the app-generated task branch.
        /// Later review commands retain the same root and `.git` directory
        /// anchors, while Git output supplies the expected branch evidence.
        func validateRootAndGit() throws {
            guard try NativeLocalWorkerTaskSnapshot.directoryIdentity(root, privateToUser: true) == rootIdentity,
                  try NativeLocalWorkerTaskSnapshot.directoryIdentity(root.appendingPathComponent(".git", isDirectory: true), privateToUser: true) == gitIdentity else {
                throw Failure.invalidSnapshot
            }
        }
    }

    static func branchName(for taskID: UUID) -> String {
        "codex/local-worker-" + taskID.uuidString.lowercased()
    }

    /// `privateParent` must be an existing 0700 Fusion-owned directory. The
    /// result is a new `task-<uuid>` child with an independent `.git` directory.
    /// A failed copy leaves an inert private artifact for later native recovery;
    /// it grants no lease and is never reused as a task checkout.
    /// The production entrypoint accepts already-open source and private-parent
    /// directory descriptors. It never turns the source descriptor into a path
    /// for copying: every source lookup is `openat`/`fstatat` under that exact
    /// descriptor, and every destination entry is created under the retained
    /// Fusion-private parent descriptor.
    static func create(taskID: UUID, sourceDescriptor: Int32, privateParentDescriptor: Int32) throws -> Snapshot {
        let sourceBefore = try sourceDirectoryMetadata(sourceDescriptor)
        let sourceGit = try sourceEntry(parent: sourceDescriptor, name: ".git", sourceDevice: sourceBefore.device)
        guard sourceGit.kind == .directory else {
            if sourceGit.kind == .regular { throw Failure.unsupportedLinkedCheckout }
            throw Failure.invalidSource
        }
        let sourceGitDescriptor = try openDirectory(parent: sourceDescriptor, name: ".git", expected: sourceGit)
        defer { Darwin.close(sourceGitDescriptor) }
        let sourceHead = try sourceEntry(parent: sourceGitDescriptor, name: "HEAD", sourceDevice: sourceBefore.device)
        guard sourceHead.kind == .regular else { throw Failure.invalidSource }
        let parentBefore = try privateDirectoryIdentity(privateParentDescriptor)
        // The snapshot destination must be a true sibling tree, not merely a
        // different inode. A selected source such as `$HOME` can otherwise
        // contain Fusion's app-private parent; `mkdirat` would then mutate the
        // selected project and recursive copying could enter its own target.
        // Compare retained descriptor identities across both canonical ancestor
        // chains before creating the first destination entry.
        let sourcePath = try path(forDirectoryDescriptor: sourceDescriptor,
                                  expected: Identity(sourceBefore.value), privateToUser: false)
        let privateParentPath = try path(forDirectoryDescriptor: privateParentDescriptor,
                                         expected: parentBefore, privateToUser: true)
        let sourceChain = try directoryChain(sourcePath)
        let privateParentChain = try directoryChain(privateParentPath)
        let sourceIdentity = Identity(sourceBefore.value)
        guard !sourceChain.contains(where: { sameDirectoryObject($0, parentBefore) }),
              !privateParentChain.contains(where: { sameDirectoryObject($0, sourceIdentity) }) else {
            throw Failure.overlappingRoots
        }

        let rootName = "task-" + taskID.uuidString.lowercased()
        guard mkdirat(privateParentDescriptor, rootName, 0o700) == 0 else {
            if errno == EEXIST { throw Failure.destinationExists }
            throw Failure.invalidPrivateRoot
        }
        let rootDescriptor = openat(privateParentDescriptor, rootName,
                                    O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard rootDescriptor >= 0 else { throw Failure.copyFailed }
        defer { Darwin.close(rootDescriptor) }
        guard fchmod(rootDescriptor, 0o700) == 0 else { throw Failure.copyFailed }

        var manifest: [String: Metadata] = [:]
        let copiedRoot = try copyDirectory(sourceDescriptor, into: rootDescriptor,
                                           expected: sourceBefore, sourceDevice: sourceBefore.device,
                                           relativePath: "", manifest: &manifest)
        try validateManifest(sourceDescriptor, sourceDevice: sourceBefore.device,
                             relativePath: "", expected: manifest)
        guard copiedRoot == sourceBefore,
              try sourceDirectoryMetadata(sourceDescriptor) == sourceBefore,
              sameDirectoryAnchor(try privateDirectoryIdentity(privateParentDescriptor), parentBefore) else {
            throw Failure.sourceChanged
        }

        let git = try entryMetadata(parent: rootDescriptor, name: ".git")
        guard git.kind == .directory else {
            if git.kind == .regular { throw Failure.unsupportedLinkedCheckout }
            throw Failure.invalidSnapshot
        }
        let gitDescriptor = try openDirectory(parent: rootDescriptor, name: ".git", expected: git)
        defer { Darwin.close(gitDescriptor) }
        let head = try entryMetadata(parent: gitDescriptor, name: "HEAD")
        guard head.kind == .regular else { throw Failure.invalidSnapshot }
        let root = try path(forDirectoryDescriptor: rootDescriptor, expected: Identity(try fstatValue(rootDescriptor)))
        let snapshot = Snapshot(taskID: taskID, root: root,
                                rootIdentity: Identity(try fstatValue(rootDescriptor)),
                                gitIdentity: Identity(try fstatValue(gitDescriptor)),
                                headIdentity: Identity(head.value))
        guard snapshot.rootIdentity != Identity(sourceBefore.value),
              snapshot.gitIdentity != Identity(sourceGit.value),
              snapshot.headIdentity != Identity(sourceHead.value) else {
            throw Failure.copyFailed
        }
        return snapshot
    }

    static func directoryIdentity(_ url: URL, privateToUser: Bool = false,
                                  requireCurrentUser: Bool = true,
                                  requireNoFlags: Bool = true) throws -> Identity {
        try validateCanonicalPath(url)
        var value = stat()
        guard lstat(url.path, &value) == 0,
              value.st_mode & S_IFMT == S_IFDIR,
              (!requireCurrentUser || value.st_uid == getuid()),
              (!requireNoFlags || value.st_flags == 0),
              (!privateToUser || value.st_mode & 0o077 == 0) else {
            throw privateToUser ? Failure.invalidPrivateRoot : Failure.invalidSource
        }
        return Identity(value)
    }

    static func regularIdentity(_ url: URL) throws -> Identity {
        try validateCanonicalPath(url)
        var value = stat()
        guard lstat(url.path, &value) == 0,
              value.st_mode & S_IFMT == S_IFREG,
              value.st_uid == getuid(),
              value.st_nlink == 1,
              value.st_flags == 0,
              value.st_size >= 0 else { throw Failure.invalidSource }
        return Identity(value)
    }

    private static func directoryChain(_ url: URL) throws -> [Identity] {
        try validateCanonicalPath(url)
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        var result: [Identity] = []
        for component in [""] + Array(url.pathComponents.dropFirst()) {
            if !component.isEmpty { current.appendPathComponent(component, isDirectory: true) }
            result.append(try directoryIdentity(current, requireCurrentUser: false, requireNoFlags: false))
        }
        return result
    }

    private static func sameDirectoryAnchor(_ lhs: Identity, _ rhs: Identity) -> Bool {
        lhs.matchesDirectoryAnchor(rhs)
    }

    /// Ancestor relationships are about the directory object, not mutable link
    /// counts or permissions. The stronger `sameDirectoryAnchor` check remains
    /// for an unchanged retained parent after copying.
    private static func sameDirectoryObject(_ lhs: Identity, _ rhs: Identity) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.generation == rhs.generation
    }

    /// Never canonicalize through a symlink. The source project and Fusion's
    /// private parent must both be made entirely of direct directory entries.
    private static func validateCanonicalPath(_ url: URL) throws {
        guard url.isFileURL, url.host == nil || url.host == "", url.query == nil,
              url.fragment == nil, url.path.hasPrefix("/"), url.path.utf8.count <= 4096,
              !url.path.utf8.contains(0) else { throw Failure.invalidSource }
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        let components = url.pathComponents.dropFirst()
        for (index, component) in components.enumerated() {
            guard component != ".", component != ".." else { throw Failure.invalidSource }
            current.appendPathComponent(component)
            var value = stat()
            guard lstat(current.path, &value) == 0,
                  value.st_mode & S_IFMT != S_IFLNK,
                  index == components.count - 1 || value.st_mode & S_IFMT == S_IFDIR else {
                throw Failure.invalidSource
            }
        }
    }

    private enum Kind { case directory, regular, unsafe }

    /// Local build products and dependency material are recreated inside the
    /// private checkout. They are deliberately omitted before inspection so a
    /// conventional generated symlink cannot cause a source snapshot to
    /// follow or adopt a path outside the authorized project. `dist` and
    /// `.next` are conventional build-output directories; `.build-deps` is a
    /// recreated local dependency checkout; `.cache` is recreated tool
    /// material. This applies only to the working tree: `.git` is required,
    /// copied, and never filtered by name.
    private static func excludesDerivedWorkingTreeEntry(_ name: String,
                                                        relativePath: String) -> Bool {
        guard relativePath != ".git", !relativePath.hasPrefix(".git/") else { return false }
        return name == ".build" || name == ".build-deps" ||
            name == ".cache" || name == ".next" ||
            name == "dist" || name == "node_modules"
    }

    /// Full source metadata is deliberately stronger than the retained
    /// destination identity. A source write that leaves its name in place still
    /// changes ctime, so the final manifest pass rejects it before the private
    /// tree is admitted to a task.
    private struct Metadata: Equatable {
        let value: stat
        let device: dev_t
        let inode: ino_t
        let generation: UInt32
        let mode: mode_t
        let owner: uid_t
        let group: gid_t
        let links: nlink_t
        let flags: UInt32
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ value: stat) {
            self.value = value
            device = value.st_dev; inode = value.st_ino; generation = value.st_gen
            mode = value.st_mode; owner = value.st_uid; group = value.st_gid
            links = value.st_nlink; flags = value.st_flags; size = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec; modifiedNanoseconds = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec; changedNanoseconds = value.st_ctimespec.tv_nsec
        }

        var kind: Kind {
            switch mode & S_IFMT {
            case S_IFDIR: return .directory
            case S_IFREG: return .regular
            default: return .unsafe
            }
        }

        var isSymbolicLink: Bool { mode & S_IFMT == S_IFLNK }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.generation == rhs.generation &&
            lhs.mode == rhs.mode && lhs.owner == rhs.owner && lhs.group == rhs.group &&
            lhs.links == rhs.links && lhs.flags == rhs.flags && lhs.size == rhs.size &&
            lhs.modifiedSeconds == rhs.modifiedSeconds && lhs.modifiedNanoseconds == rhs.modifiedNanoseconds &&
            lhs.changedSeconds == rhs.changedSeconds && lhs.changedNanoseconds == rhs.changedNanoseconds
        }
    }

    private static func sourceDirectoryMetadata(_ descriptor: Int32) throws -> Metadata {
        let metadata = Metadata(try fstatValue(descriptor))
        guard descriptor >= 0, metadata.kind == .directory, metadata.owner == getuid(),
              metadata.flags == 0, metadata.links >= 1 else { throw Failure.invalidSource }
        return metadata
    }

    private static func privateDirectoryIdentity(_ descriptor: Int32) throws -> Identity {
        let metadata = Metadata(try fstatValue(descriptor))
        guard descriptor >= 0, metadata.kind == .directory, metadata.owner == getuid(),
              metadata.flags == 0, metadata.mode & 0o077 == 0, metadata.links >= 1 else {
            throw Failure.invalidPrivateRoot
        }
        return Identity(metadata.value)
    }

    private static func sourceEntry(parent: Int32, name: String, sourceDevice: dev_t? = nil) throws -> Metadata {
        try validateName(name)
        var value = stat()
        guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.invalidSource }
        let metadata = Metadata(value)
        guard metadata.owner == getuid(), metadata.flags == 0,
              sourceDevice == nil || metadata.device == sourceDevice,
              metadata.kind != .unsafe,
              metadata.kind != .regular || metadata.links == 1 else {
            throw Failure.invalidSource
        }
        return metadata
    }

    /// A conventional derived entry may be either a directory or a symlink
    /// supplied by a package manager. Its target is never inspected. A regular
    /// file with the same name remains ordinary source and is copied normally;
    /// any other special entry stays invalid.
    private static func skipsDerivedWorkingTreeEntry(parent: Int32, name: String,
                                                      relativePath: String,
                                                      sourceDevice: dev_t) throws -> Bool {
        guard excludesDerivedWorkingTreeEntry(name, relativePath: relativePath) else { return false }
        try validateName(name)
        var value = stat()
        guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw Failure.invalidSource
        }
        let metadata = Metadata(value)
        guard metadata.owner == getuid(), metadata.flags == 0,
              metadata.device == sourceDevice else {
            throw Failure.invalidSource
        }
        switch metadata.kind {
        case .directory: return true
        case .regular: return false
        case .unsafe:
            guard metadata.isSymbolicLink else { throw Failure.invalidSource }
            return true
        }
    }

    private static func entryMetadata(parent: Int32, name: String) throws -> Metadata {
        try validateName(name)
        var value = stat()
        guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.invalidSnapshot }
        return Metadata(value)
    }

    private static func openDirectory(parent: Int32, name: String, expected: Metadata) throws -> Int32 {
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw Failure.invalidSource }
        let actual = Metadata(try fstatValue(descriptor))
        guard actual == expected else { Darwin.close(descriptor); throw Failure.sourceChanged }
        return descriptor
    }

    private static func copyDirectory(_ source: Int32, into destination: Int32,
                                      expected: Metadata, sourceDevice: dev_t,
                                      relativePath: String, manifest: inout [String: Metadata]) throws -> Metadata {
        guard try sourceDirectoryMetadata(source) == expected else { throw Failure.sourceChanged }
        try validateDestinationDirectory(destination)
        guard manifest.updateValue(expected, forKey: relativePath) == nil else { throw Failure.invalidSource }
        let names = try directoryEntries(source)
        for name in names {
            let childPath = relativePath.isEmpty ? name : relativePath + "/" + name
            if try skipsDerivedWorkingTreeEntry(parent: source, name: name,
                                                relativePath: relativePath,
                                                sourceDevice: sourceDevice) {
                continue
            }
            let sourceEntryMetadata = try sourceEntry(parent: source, name: name, sourceDevice: sourceDevice)
            switch sourceEntryMetadata.kind {
            case .directory:
                let sourceChild = try openDirectory(parent: source, name: name, expected: sourceEntryMetadata)
                defer { Darwin.close(sourceChild) }
                guard mkdirat(destination, name, 0o700) == 0 else { throw Failure.copyFailed }
                let destinationChild = openat(destination, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                guard destinationChild >= 0 else { throw Failure.copyFailed }
                defer { Darwin.close(destinationChild) }
                guard fchmod(destinationChild, 0o700) == 0 else { throw Failure.copyFailed }
                _ = try copyDirectory(sourceChild, into: destinationChild, expected: sourceEntryMetadata,
                                      sourceDevice: sourceDevice, relativePath: childPath, manifest: &manifest)
            case .regular:
                try copyRegular(sourceParent: source, destinationParent: destination, name: name,
                                expected: sourceEntryMetadata)
                guard manifest.updateValue(sourceEntryMetadata, forKey: childPath) == nil else { throw Failure.invalidSource }
            case .unsafe:
                throw Failure.invalidSource
            }
        }
        guard try sourceDirectoryMetadata(source) == expected else { throw Failure.sourceChanged }
        // APFS rejects `fsync` on directory descriptors with `EINVAL`; regular
        // file data is already synchronized before this point, and the task is
        // not admitted or journaled until its later branch/status evidence is
        // complete. Other directory-sync failures remain fatal.
        if fsync(destination) != 0, errno != EINVAL { throw Failure.copyFailed }
        try validateDestinationDirectory(destination)
        return expected
    }

    private static func copyRegular(sourceParent: Int32, destinationParent: Int32,
                                    name: String, expected: Metadata) throws {
        let source = openat(sourceParent, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard source >= 0 else { throw Failure.invalidSource }
        defer { Darwin.close(source) }
        guard Metadata(try fstatValue(source)) == expected else { throw Failure.sourceChanged }
        let mode: mode_t = 0o600 | (expected.mode & 0o100)
        let destination = openat(destinationParent, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode)
        guard destination >= 0 else { throw Failure.copyFailed }
        defer { Darwin.close(destination) }
        guard fcopyfile(source, destination, nil, copyfile_flags_t(COPYFILE_DATA)) == 0,
              fchmod(destination, mode) == 0,
              fsync(destination) == 0,
              Metadata(try fstatValue(source)) == expected else { throw Failure.sourceChanged }
        let copied = Metadata(try fstatValue(destination))
        guard copied.kind == .regular, copied.owner == getuid(), copied.flags == 0,
              copied.links == 1, copied.mode & 0o777 == mode, copied.size == expected.size else {
            throw Failure.copyFailed
        }
    }

    private static func validateManifest(_ source: Int32, sourceDevice: dev_t,
                                         relativePath: String, expected: [String: Metadata]) throws {
        let current = try sourceDirectoryMetadata(source)
        guard expected[relativePath] == current else { throw Failure.sourceChanged }
        let names = try directoryEntries(source)
        var observed = Set<String>()
        for name in names {
            let childPath = relativePath.isEmpty ? name : relativePath + "/" + name
            if try skipsDerivedWorkingTreeEntry(parent: source, name: name,
                                                relativePath: relativePath,
                                                sourceDevice: sourceDevice) {
                continue
            }
            let entry = try sourceEntry(parent: source, name: name, sourceDevice: sourceDevice)
            guard expected[childPath] == entry, observed.insert(name).inserted else { throw Failure.sourceChanged }
            if entry.kind == .directory {
                let child = try openDirectory(parent: source, name: name, expected: entry)
                defer { Darwin.close(child) }
                try validateManifest(child, sourceDevice: sourceDevice, relativePath: childPath, expected: expected)
            }
        }
        let prefix = relativePath.isEmpty ? "" : relativePath + "/"
        let expectedChildren = Set(expected.keys.compactMap { candidate -> String? in
            guard candidate != relativePath, candidate.hasPrefix(prefix) else { return nil }
            let remainder = String(candidate.dropFirst(prefix.count))
            return remainder.contains("/") ? nil : remainder
        })
        guard observed == expectedChildren else { throw Failure.sourceChanged }
    }

    private static func validateDestinationDirectory(_ descriptor: Int32) throws {
        let metadata = Metadata(try fstatValue(descriptor))
        guard metadata.kind == .directory, metadata.owner == getuid(), metadata.flags == 0,
              metadata.mode & 0o777 == 0o700, metadata.links >= 1 else { throw Failure.copyFailed }
    }

    private static func directoryEntries(_ descriptor: Int32) throws -> [String] {
        // `F_DUPFD` shares a directory stream offset with the original lease
        // descriptor. Reopen `.` under that descriptor instead, so the final
        // manifest pass observes the full tree rather than its prior EOF.
        let scan = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard scan >= 0, let stream = fdopendir(scan) else {
            if scan >= 0 { Darwin.close(scan) }
            throw Failure.invalidSource
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw Failure.invalidSource }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            guard length > 0,
                  let name = withUnsafeBytes(of: entry.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) }),
                  Data(name.utf8).count == length else { throw Failure.invalidSource }
            if name == "." || name == ".." { continue }
            try validateName(name)
            names.append(name)
        }
        return names.sorted { Data($0.utf8).lexicographicallyPrecedes(Data($1.utf8)) }
    }

    private static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= NAME_MAX,
              !name.utf8.contains(0), !name.contains("/") else { throw Failure.invalidSource }
    }

    private static func fstatValue(_ descriptor: Int32) throws -> stat {
        var value = stat()
        guard descriptor >= 0, fstat(descriptor, &value) == 0 else { throw Failure.invalidSource }
        return value
    }

    private static func path(forDirectoryDescriptor descriptor: Int32, expected: Identity,
                             privateToUser: Bool = true) throws -> URL {
        var storage = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &storage) == 0,
              let end = storage.firstIndex(of: 0) else { throw Failure.invalidSource }
        let bytes = Data(storage.prefix(end).map { UInt8(bitPattern: $0) })
        guard let path = String(data: bytes, encoding: .utf8), Data(path.utf8) == bytes else {
            throw Failure.invalidSource
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try validateCanonicalPath(url)
        guard try directoryIdentity(url, privateToUser: privateToUser) == expected else {
            throw privateToUser ? Failure.invalidSnapshot : Failure.invalidSource
        }
        return url
    }
}
