import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Serial worker-owned scratch, not repository authority. Construct before any
/// filesystem work; retain through all locator/process/EOF and native workers.
/// closeAfterDrain is a caller assertion of actual drain, never a cancellation.
/// No recursive deletion, and no deletion at deinit. Namespace checks are not
/// atomic protection against a hostile same-user rename after the last check.
final class NativeGitIndexMutationScratch {
    enum Failure: Error, Equatable { case invalidState, unavailable, changed, tooLarge, invalidObjectID }
    enum Cleanup: Equatable { case removed, retainedForInspection }
    struct Locations {
        let root: URL, locator: URL, home: URL
        /// Borrowed until closeAfterDrain. Callers must not close these.
        let locatorDescriptor: Int32, homeDescriptor: Int32
    }
    struct Capture {
        let bytes: Data
        let metadata: ProjectContentMetadata
        fileprivate let owner: UUID
        fileprivate let path: String
        fileprivate let seal: FileSeal
        fileprivate let sha256: Data
        fileprivate let objectID: Data?
    }
    private struct Binding {
        let seal: FileSeal
        let sha256: Data
        let limit: Int
    }
    fileprivate struct FileSeal: Equatable {
        let metadata: ProjectContentMetadata
        let mode: mode_t, uid: uid_t, gid: gid_t
    }
    private final class Descriptor {
        let fd: Int32
        let reservation: ProjectResourceBudget.Reservation
        init(_ fd: Int32, _ reservation: ProjectResourceBudget.Reservation) { self.fd = fd; self.reservation = reservation }
        deinit { Darwin.close(fd); reservation.release() }
    }
    private struct Directory {
        let descriptor: Descriptor
        let identity: ProjectDescriptorIdentity
    }
    private let id = UUID()
    private let budget: ProjectResourceBudget
    private var descriptors: [String: Descriptor] = [:]
    private var directories: [String: Directory] = [:]
    private var bindings: [String: Binding] = [:]
    private var allocated = false, began = false
    private var cleanup: Cleanup?
    private var rootName: String?
    private var expectedObjectID: Data?
    private(set) var rootForInspection: URL?

    init(budget: ProjectResourceBudget) { self.budget = budget }

    func allocate(check: () throws -> Void = {}) throws -> Locations {
        guard !began, cleanup == nil else { throw Failure.invalidState }
        began = true; try check()
        let temporaryParent = try openOwned(key: "parent") { open("/private/tmp", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        var template = Array("/private/tmp/FusionGitMutation-XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw Failure.unavailable }
        let root = URL(fileURLWithPath: String(cString: template), isDirectory: true)
        rootForInspection = root; rootName = root.lastPathComponent // Retain even if the next open/check fails.
        try check()
        let rootFD = try openOwned(key: "") { openat(temporaryParent.fd, root.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        try registerDirectory("", descriptor: rootFD, parent: temporaryParent.fd, name: root.lastPathComponent)
        guard try ProjectContentPOSIXFileSystem().isLocalAPFS(rootFD.fd) else { throw Failure.unavailable }
        try check()
        for path in ["locator", "home", "home/objects"] {
            let (parentPath, name) = split(path)
            let parent = try directory(parentPath)
            guard mkdirat(parent, name, 0o700) == 0 else { throw Failure.unavailable }
            let child = try openOwned(key: path) { openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            try registerDirectory(path, descriptor: child, parent: parent, name: name)
            try check()
        }
        try validateAllDirectories()
        allocated = true
        return Locations(root: root, locator: root.appendingPathComponent("locator", isDirectory: true),
            home: root.appendingPathComponent("home", isDirectory: true),
            locatorDescriptor: try directory("locator"), homeDescriptor: try directory("home"))
    }

    func writeCandidateIndex(_ bytes: Data, check: () throws -> Void = {}) throws {
        try requireAllocated()
        _ = try GitIndexValidation.validate(bytes, check: check)
        try write(bytes, path: "home/candidate.index", limit: GitIndexValidation.maximumBytes, sealed: false, check: check)
    }
    func writeSealedInput(_ bytes: Data, check: () throws -> Void = {}) throws {
        try requireAllocated()
        try write(bytes, path: "home/sealed-input", limit: NativeGitLooseBlobVerification.maximumContentBytes, sealed: true, check: check)
    }
    func writeSealedPatch(_ bytes: Data, check: () throws -> Void = {}) throws {
        try requireAllocated()
        try write(bytes, path: "home/sealed-patch", limit: GitSelectedDiff.maximumRawBytes, sealed: true, check: check)
    }
    func readCandidateIndex(check: () throws -> Void = {}) throws -> Capture {
        try requireAllocated()
        let result = try read("home/candidate.index", limit: GitIndexValidation.maximumBytes, collect: true, check: check)
        // A malformed/partial generated index never becomes eligible for cleanup.
        _ = try GitIndexValidation.validate(result.bytes, check: check)
        bindings[result.path] = Binding(seal: result.seal, sha256: result.sha256, limit: GitIndexValidation.maximumBytes)
        return result
    }
    func readLooseObject(objectID: Data, check: () throws -> Void = {}) throws -> Capture {
        try requireAllocated()
        guard objectID.count == 20, objectID.contains(where: { $0 != 0 }),
              expectedObjectID == nil || expectedObjectID == objectID else { throw Failure.invalidObjectID }
        expectedObjectID = objectID
        let hex = objectID.map { String(format: "%02x", $0) }.joined()
        let fanout = "home/objects/" + hex.prefix(2)
        _ = try directory(fanout, adoptGenerated: true)
        let result = try read(fanout + "/" + hex.dropFirst(2), limit: NativeGitLooseBlobVerification.maximumCompressedBytes, collect: true, check: check)
        return Capture(bytes: result.bytes, metadata: result.metadata, owner: id, path: result.path,
                       seal: result.seal, sha256: result.sha256, objectID: objectID)
    }
    func acceptVerifiedLooseObject(_ capture: Capture, verification: NativeGitLooseBlobVerification.Verified) throws {
        try requireAllocated()
        guard capture.owner == id, let objectID = capture.objectID, objectID == expectedObjectID,
              verification.gitSHA1 == objectID, verification.compressedByteCount == capture.bytes.count,
              verification.compressedSHA256 == capture.sha256 else { throw Failure.changed }
        bindings[capture.path] = Binding(seal: capture.seal, sha256: capture.sha256, limit: NativeGitLooseBlobVerification.maximumCompressedBytes)
    }

    /// Idempotent, closes all owned descriptors even if evidence remains. Only
    /// successful native writes/validated captures and exact locator fixtures
    /// can be removed. Unknown lock/temp files and retargeted directories remain.
    func closeAfterDrain() -> Cleanup {
        if let cleanup { return cleanup }
        var result: Cleanup = .removed
        if rootForInspection != nil {
            do {
                try validateAllDirectories()
                for path in bindings.keys.sorted() { try removeBoundFile(path, binding: bindings[path]!) }
                let locatorFiles = [
                    ("locator/capability-repository/.git/config", Data("[core]\nrepositoryformatversion = 0\nbare = false\n".utf8)),
                    ("locator/capability-repository/.git/HEAD", Data("ref: refs/heads/main\n".utf8)),
                    ("locator/capability-repository/probe.txt", Data("probe\n".utf8))]
                for (path, bytes) in locatorFiles { try removeLocatorFileIfPresent(path, expected: bytes) }
                var paths = ["locator/capability-repository/.git/objects", "locator/capability-repository/.git/refs",
                    "locator/capability-repository/.git", "locator/capability-repository", "locator/capability-home"]
                if let oid = expectedObjectID { paths += ["home/objects/" + oid.prefix(1).map { String(format: "%02x", $0) }.joined()] }
                paths += ["home/objects", "home", "locator", ""]
                for path in paths { try removeDirectoryIfPresent(path) }
            } catch { result = .retainedForInspection }
        }
        allocated = false; cleanup = result
        directories.removeAll(); descriptors.removeAll()
        return result
    }

    private func requireAllocated() throws {
        guard allocated, cleanup == nil else { throw Failure.invalidState }
        try validateAllDirectories()
    }
    private func write(_ bytes: Data, path: String, limit: Int, sealed: Bool, check: () throws -> Void) throws {
        try check(); guard bytes.count <= limit else { throw Failure.tooLarge }
        let (parentPath, name) = split(path), parent = try directory(parentPath)
        // No existing binding is cleared if exclusive creation fails.
        let key = "file:" + path
        let fd = try openOwned(key: key) { openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        var completed = false
        defer { if completed { descriptors[key] = nil } }
        let created = try heldFile(fd.fd)
        try check()
        var offset = 0
        while offset < bytes.count {
            try check()
            let start = bytes.index(bytes.startIndex, offsetBy: offset), end = bytes.index(start, offsetBy: min(16_384, bytes.count - offset))
            let amount = bytes[start..<end].withUnsafeBytes { pwrite(fd.fd, $0.baseAddress, $0.count, off_t(offset)) }
            guard amount > 0, amount <= end - start else { throw Failure.unavailable }
            offset += amount
        }
        if sealed { guard fchmod(fd.fd, 0o400) == 0 else { throw Failure.unavailable } }
        try check()
        let result = try read(path, limit: limit, collect: false, check: check)
        guard result.metadata.identity == created.metadata.identity, try heldFile(fd.fd) == result.seal,
              result.metadata.byteCount == bytes.count, result.sha256 == Data(SHA256.hash(data: bytes)) else { throw Failure.changed }
        bindings[path] = Binding(seal: result.seal, sha256: result.sha256, limit: limit)
        completed = true
    }
    private func read(_ path: String, limit: Int, collect: Bool, check: () throws -> Void) throws -> Capture {
        try check()
        let (parentPath, name) = split(path), parent = try directory(parentPath, adoptGenerated: true)
        let linked = try namedFile(name, parent: parent)
        guard linked.metadata.identity.device == (try ProjectDescriptorIdentity.read(parent)).device else { throw Failure.changed }
        guard linked.metadata.byteCount >= 0, linked.metadata.byteCount <= limit else { throw Failure.tooLarge }
        let key = "read:" + path
        let fd = try openOwned(key: key) { openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        defer { descriptors[key] = nil }
        guard try heldFile(fd.fd) == linked else { throw Failure.changed }
        var bytes = Data(), hash = SHA256(), offset = 0
        while true {
            try check()
            var buffer = [UInt8](repeating: 0, count: min(16_384, limit + 1 - offset))
            let amount = buffer.withUnsafeMutableBytes { pread(fd.fd, $0.baseAddress, $0.count, off_t(offset)) }
            guard amount >= 0 else { throw Failure.unavailable }
            if amount == 0 { break }
            offset += amount; guard offset <= limit else { throw Failure.tooLarge }
            let chunk = Data(buffer.prefix(amount)); hash.update(data: chunk)
            if collect { bytes.append(chunk) }
        }
        try check()
        guard offset == linked.metadata.byteCount, try heldFile(fd.fd) == linked,
              try namedFile(name, parent: parent) == linked else { throw Failure.changed }
        _ = try directory(parentPath)
        return Capture(bytes: bytes, metadata: linked.metadata, owner: id, path: path, seal: linked,
                       sha256: Data(hash.finalize()), objectID: nil)
    }
    private func openOwned(key: String, body: () -> Int32) throws -> Descriptor {
        guard descriptors[key] == nil else { throw Failure.invalidState }
        let reservation = try budget.reserve([.init(.fileDescriptor)])
        let fd = body()
        guard fd >= 0 else { reservation.release(); throw Failure.unavailable }
        let owner = Descriptor(fd, reservation); descriptors[key] = owner
        return owner // Adopted before any metadata or caller checkpoint.
    }
    private func split(_ path: String) -> (String, String) {
        if let slash = path.lastIndex(of: "/") { return (String(path[..<slash]), String(path[path.index(after: slash)...])) }
        return ("", path)
    }
    private func registerDirectory(_ path: String, descriptor: Descriptor, parent: Int32, name: String) throws {
        let identity = try directoryIdentity(descriptor.fd, privateToUser: !isFanout(path))
        guard try namedDirectory(name, parent: parent, privateToUser: !isFanout(path)) == identity,
              identity.device == (try ProjectDescriptorIdentity.read(parent)).device else { throw Failure.changed }
        directories[path] = Directory(descriptor: descriptor, identity: identity)
    }
    private func directory(_ path: String, adoptGenerated: Bool = false) throws -> Int32 {
        if let current = directories[path] {
            let parent: Int32, name: String
            if path.isEmpty { guard let held = descriptors["parent"], let rootName else { throw Failure.changed }; parent = held.fd; name = rootName }
            else { let pair = split(path); parent = try directory(pair.0); name = pair.1 }
            guard try directoryIdentity(current.descriptor.fd, privateToUser: !isFanout(path)) == current.identity,
                  try namedDirectory(name, parent: parent, privateToUser: !isFanout(path)) == current.identity else { throw Failure.changed }
            return current.descriptor.fd
        }
        guard adoptGenerated, !path.isEmpty else { throw Failure.changed }
        let (parentPath, name) = split(path)
        let parent = try directory(parentPath, adoptGenerated: true)
        let fd = try openOwned(key: path) { openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        try registerDirectory(path, descriptor: fd, parent: parent, name: name)
        return fd.fd
    }
    private func validateAllDirectories() throws {
        guard directories[""] != nil else { throw Failure.changed }
        for path in directories.keys { _ = try directory(path) }
    }
    private func isFanout(_ path: String) -> Bool { path.hasPrefix("home/objects/") && path.utf8.count == 15 }
    private func directoryIdentity(_ fd: Int32, privateToUser: Bool = true) throws -> ProjectDescriptorIdentity {
        var value = stat(); guard fstat(fd, &value) == 0 else { throw Failure.unavailable }
        guard value.st_mode & S_IFMT == S_IFDIR, value.st_uid == getuid(), value.st_mode & (privateToUser ? 0o077 : 0o022) == 0, value.st_flags == 0 else { throw Failure.changed }
        return try ProjectDescriptorIdentity(metadata: value)
    }
    private func namedDirectory(_ name: String, parent: Int32, privateToUser: Bool = true) throws -> ProjectDescriptorIdentity {
        var value = stat(); guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.unavailable }
        guard value.st_mode & S_IFMT == S_IFDIR, value.st_uid == getuid(), value.st_mode & (privateToUser ? 0o077 : 0o022) == 0, value.st_flags == 0 else { throw Failure.changed }
        return try ProjectDescriptorIdentity(metadata: value)
    }
    private func heldFile(_ fd: Int32) throws -> FileSeal {
        var value = stat(); guard fstat(fd, &value) == 0 else { throw Failure.unavailable }; return try fileSeal(value)
    }
    private func namedFile(_ name: String, parent: Int32) throws -> FileSeal {
        var value = stat(); guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.unavailable }; return try fileSeal(value)
    }
    private func fileSeal(_ value: stat) throws -> FileSeal {
        guard value.st_mode & S_IFMT == S_IFREG, value.st_uid == getuid(), value.st_nlink == 1,
              value.st_flags == 0 else { throw Failure.changed }
        return FileSeal(metadata: try ProjectContentMetadata(value), mode: value.st_mode, uid: value.st_uid, gid: value.st_gid)
    }
    private func removeBoundFile(_ path: String, binding: Binding) throws {
        let result = try read(path, limit: binding.limit, collect: false, check: {})
        guard result.seal == binding.seal, result.sha256 == binding.sha256 else { throw Failure.changed }
        let (parentPath, name) = split(path), parent = try directory(parentPath)
        guard try namedFile(name, parent: parent) == binding.seal, unlinkat(parent, name, 0) == 0 else { throw Failure.changed }
    }
    private func removeLocatorFileIfPresent(_ path: String, expected: Data) throws {
        let (parentPath, name) = split(path)
        guard let parent = try optionalDirectory(parentPath) else { return }
        var value = stat()
        if fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) != 0 { if errno == ENOENT { return }; throw Failure.unavailable }
        let result = try read(path, limit: expected.count, collect: true, check: {})
        guard result.bytes == expected else { throw Failure.changed }
        try removeBoundFile(path, binding: Binding(seal: result.seal, sha256: result.sha256, limit: expected.count))
    }
    private func optionalDirectory(_ path: String) throws -> Int32? {
        if path.isEmpty { return try directory("") }
        let (parentPath, name) = split(path)
        guard let parent = try optionalDirectory(parentPath) else { return nil }
        var value = stat()
        if fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) != 0 { if errno == ENOENT { return nil }; throw Failure.unavailable }
        return try directory(path, adoptGenerated: true)
    }
    private func removeDirectoryIfPresent(_ path: String) throws {
        guard let fd = try optionalDirectory(path) else { return }
        let parent: Int32, name: String
        if path.isEmpty { guard let held = descriptors["parent"], let rootName else { throw Failure.changed }; parent = held.fd; name = rootName }
        else { let pair = split(path); parent = try directory(pair.0); name = pair.1 }
        guard try namedDirectory(name, parent: parent, privateToUser: !isFanout(path)) == directoryIdentity(fd, privateToUser: !isFanout(path)), unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw Failure.changed }
        directories[path] = nil; descriptors[path] = nil
    }
}
