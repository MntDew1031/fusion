import Darwin
import Foundation
import FusionCore

struct ProjectBookmarkResolution: Sendable {
    let url: URL
    let isStale: Bool
    var rootIdentity: ProjectBookmarkRootIdentity? = nil
}

struct ProjectBookmarkRootIdentity: Sendable {
    static let resourceKeys: Set<URLResourceKey> = [.fileIdentifierKey, .volumeUUIDStringKey]
    let fileID: UInt64
    let volumeID: UUID

    init?(bookmark: Data) throws {
        let values = URL.resourceValues(forKeys: Self.resourceKeys, fromBookmarkData: bookmark)
        // Older grants did not request the file identifier when creating the bookmark.
        guard let fileID = values?.fileIdentifier else { return nil }
        guard let value = values?.volumeUUIDString, let volumeID = UUID(uuidString: value) else {
            throw ProjectError.rootContinuityUnproven
        }
        self.fileID = fileID
        self.volumeID = volumeID
    }

    func validate(_ root: ProjectOpenedRoot) throws {
        var info = stat()
        guard fstat(root.descriptor, &info) == 0, UInt64(info.st_ino) == fileID,
              (try? NativeLocalWorkerVolumeIdentity.read(from: root.descriptor)) == volumeID else {
            throw ProjectError.rootContinuityUnproven
        }
    }
}

protocol SecurityScopedBookmarking: Sendable {
    func start(_ url: URL) -> Bool
    func stop(_ url: URL)
    func createReadOnly(_ url: URL) throws -> Data
    func createReadWrite(_ url: URL) throws -> Data
    func createProjectBookmark(_ url: URL, opened: ProjectOpenedRoot) throws -> Data
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution
}

extension SecurityScopedBookmarking {
    func createProjectBookmark(_ url: URL, opened: ProjectOpenedRoot) throws -> Data { try createReadWrite(url) }
}

struct SecurityScopedBookmarks: SecurityScopedBookmarking {
    func createProjectBookmark(_ url: URL, opened: ProjectOpenedRoot) throws -> Data {
        let data = try url.bookmarkData(options: [.withSecurityScope],
            includingResourceValuesForKeys: ProjectBookmarkRootIdentity.resourceKeys, relativeTo: nil)
        guard let identity = try ProjectBookmarkRootIdentity(bookmark: data) else {
            throw ProjectError.rootContinuityUnproven
        }
        try identity.validate(opened)
        return data
    }
    func start(_ url: URL) -> Bool { url.startAccessingSecurityScopedResource() }
    func stop(_ url: URL) { url.stopAccessingSecurityScopedResource() }
    func createReadWrite(_ url: URL) throws -> Data {
        do {
            return try url.bookmarkData(options: [.withSecurityScope],
                                        includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch { throw ProjectError.permissionLost }
    }
    func createReadOnly(_ url: URL) throws -> Data {
        do {
            return try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                        includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch { throw ProjectError.permissionLost }
    }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        guard !data.isEmpty else { throw ProjectError.metadataCorrupt }
        guard data.count <= ProjectLimits.maximumBookmarkBytes else { throw ProjectError.bookmarkByteLimit }
        do {
            var stale = false
            let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            return try ProjectBookmarkResolution(url: url, isStale: stale, rootIdentity: ProjectBookmarkRootIdentity(bookmark: data))
        } catch { throw ProjectError.rootContinuityUnproven }
    }
}

protocol ProjectSelectedRootOpening: Sendable {
    func open(_ pickerURL: URL, budget: ProjectResourceBudget) throws -> ProjectOpenedRoot
    func validate(_ pickerURL: URL, opened: ProjectOpenedRoot, budget: ProjectResourceBudget) throws
}

extension ProjectSelectedRootOpening {
    func validate(_ pickerURL: URL, opened: ProjectOpenedRoot, budget: ProjectResourceBudget) throws {
        let current = try open(pickerURL, budget: budget)
        defer { current.close() }
        guard current.identity == opened.identity,
              try ProjectDescriptorIdentity.read(opened.descriptor) == opened.identity else {
            throw ProjectError.rootContinuityUnproven
        }
    }
}

/// Only a private picker selection enters this adapter. It never reads file data.
/// This initial policy supports conventional local APFS; arbitrary provider roots
/// and provider-level offline guarantees remain unsupported acceptance classes.
struct ProjectSelectedRootOpener: ProjectSelectedRootOpening {
    func open(_ pickerURL: URL, budget: ProjectResourceBudget) throws -> ProjectOpenedRoot {
        guard pickerURL.isFileURL, pickerURL.host == nil || pickerURL.host == "", pickerURL.query == nil,
              pickerURL.fragment == nil else { throw ProjectError.invalidPath }
        let path = try pickerURL.withUnsafeFileSystemRepresentation { pointer -> [UInt8] in
            guard let pointer else { throw ProjectError.invalidPath }
            let count = strnlen(pointer, ProjectLimits.maximumRelativePathBytes + 1)
            guard count > 1, count <= ProjectLimits.maximumRelativePathBytes else { throw ProjectError.pathByteLimit }
            return Array(UnsafeRawBufferPointer(start: pointer, count: count))
        }
        guard path.first == 47 else { throw ProjectError.invalidPath }
        let components = try path.split(separator: 47).map { try ProjectRawName(bytes: Data($0)) }
        _ = try ProjectRelativePath(components: components)
        let rawNames = components.map(\.bytes)
        for blocked in [Data("CloudStorage".utf8), Data("Mobile Documents".utf8)] {
            if rawNames.contains(blocked) { throw ProjectError.unsupportedVolume }
        }
        let values: URLResourceValues
        do { values = try pickerURL.resourceValues(forKeys: [.volumeIsLocalKey, .isUbiquitousItemKey, .isSymbolicLinkKey, .isAliasFileKey]) }
        catch { throw ProjectError.unsupportedVolume }
        // Foundation returns nil for this key on ordinary local fixtures on the
        // development OS. Query the documented iCloud-target Boolean explicitly;
        // do not convert an unknown resource value into a reassuring false default.
        let isUbiquitous = values.isUbiquitousItem ?? FileManager.default.isUbiquitousItem(at: pickerURL)
        guard values.volumeIsLocal == true, !isUbiquitous else { throw ProjectError.unsupportedVolume }
        guard values.isSymbolicLink == false, values.isAliasFile == false else { throw ProjectError.invalidPath }
        var current = try directory(parent: AT_FDCWD, name: [47, 0], budget: budget)
        do {
            for component in components {
                let next = try directory(parent: current.descriptor, name: Array(component.bytes) + [0], budget: budget)
                current.close(); current = next
            }
            var filesystem = statfs()
            guard fstatfs(current.descriptor, &filesystem) == 0, (filesystem.f_flags & UInt32(MNT_LOCAL)) != 0 else {
                throw ProjectError.unsupportedVolume
            }
            let type = withUnsafePointer(to: &filesystem.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSNAMELEN)) { String(cString: $0) }
            }
            guard type == "apfs" else { throw ProjectError.unsupportedVolume }
            let identity = try ProjectDescriptorIdentity.read(current.descriptor)
            guard identity.isDirectory, identity == current.identity else { throw ProjectError.rootContinuityUnproven }
            return current
        } catch { current.close(); throw error }
    }

    private func directory(parent: Int32, name: [UInt8], budget: ProjectResourceBudget) throws -> ProjectOpenedRoot {
        let slot = try budget.reserve([.init(.fileDescriptor)])
        let descriptor = name.withUnsafeBytes { bytes in
            openat(parent, bytes.baseAddress!.assumingMemoryBound(to: CChar.self), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            let failure = errno; slot.release()
            if failure == ENOENT { throw ProjectError.rootMissing }
            throw ProjectError.permissionLost
        }
        do { return try ProjectOpenedRoot(descriptor: descriptor, reservation: slot) }
        catch { Darwin.close(descriptor); slot.release(); throw error }
    }
}

/// Ownership wrapper shared only with injected root openers. It does not mint a
/// reader lease: the access actor must bind a live grant and a window first.
final class ProjectOpenedRoot: @unchecked Sendable {
    let descriptor: Int32
    let identity: ProjectDescriptorIdentity
    private let reservation: ProjectResourceBudget.Reservation
    private let lock = NSLock()
    private var closed = false

    init(descriptor: Int32, reservation: ProjectResourceBudget.Reservation) throws {
        identity = try ProjectDescriptorIdentity.read(descriptor)
        guard identity.isDirectory else { throw ProjectError.invalidEntry }
        self.descriptor = descriptor; self.reservation = reservation
    }
    func close() {
        lock.lock(); defer { lock.unlock() }
        if !closed { closed = true; Darwin.close(descriptor); reservation.release() }
    }
    deinit { close() }
}
