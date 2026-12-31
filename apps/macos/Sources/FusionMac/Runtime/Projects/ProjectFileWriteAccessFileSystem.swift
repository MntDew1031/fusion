import Darwin
import CoreFoundation
import Foundation
import FusionCore

enum ProjectFileWriteAccessError: String, Error, Equatable, Sendable {
    case invalidSelection
    case scopeUnavailable
    case changed
    case sourceChanged
    case notRegularFile
    case hardLink
    case unsupportedVolume
    case descriptorLimit
    case alreadyClaimed
    case closed
}

struct ProjectFileWriteAccessMetadata: Equatable, Sendable {
    let identity: ProjectDescriptorIdentity
    let byteCount: Int64
    let linkCount: UInt64
    let flags: UInt32
    let changeSeconds: Int64
    let changeNanoseconds: Int64

    init(_ metadata: Darwin.stat) throws {
        identity = try ProjectDescriptorIdentity(metadata: metadata)
        byteCount = Int64(metadata.st_size)
        linkCount = UInt64(metadata.st_nlink)
        flags = metadata.st_flags
        changeSeconds = Int64(metadata.st_ctimespec.tv_sec)
        changeNanoseconds = Int64(metadata.st_ctimespec.tv_nsec)
    }
}

/// Descriptor-only S1b seam. It can identify the selected source but has no
/// mutation operation; S2 owns every write primitive and its fault contract.
protocol ProjectFileWriteAccessFileSystem: Sendable {
    func rawPathComponents(of url: URL) throws -> [Data]
    func sourceURL(under projectRootURL: URL,
                   relativePath: ProjectRelativePath) throws -> URL
    func metadata(of descriptor: Int32) throws -> ProjectFileWriteAccessMetadata
    func metadata(at name: Data, in parent: Int32) throws -> ProjectFileWriteAccessMetadata
    func isLocalAPFS(_ descriptor: Int32) throws -> Bool
    func duplicateDirectory(_ descriptor: Int32) throws -> Int32
    func openProjectDirectory(_ url: URL,
                              permit: ProjectFileWriteAccessAdmissionPermit) throws -> Int32
    func openDirectory(at name: Data, in parent: Int32) throws -> Int32
    func openFile(at name: Data, in parent: Int32,
                  permit: ProjectFileWriteAccessAdmissionPermit) throws -> Int32
    func close(_ descriptor: Int32)
}

struct ProjectFileWriteAccessPOSIXFileSystem: ProjectFileWriteAccessFileSystem {
    func rawPathComponents(of url: URL) throws -> [Data] {
        guard url.isFileURL, url.host == nil || url.host == "", url.query == nil,
              url.fragment == nil else { throw ProjectFileWriteAccessError.invalidSelection }
        let bytes = try url.withUnsafeFileSystemRepresentation { pointer -> Data in
            guard let pointer else { throw ProjectFileWriteAccessError.invalidSelection }
            let count = strnlen(pointer, ProjectLimits.maximumRelativePathBytes + 1)
            guard count > 1, count <= ProjectLimits.maximumRelativePathBytes,
                  pointer.pointee == CChar(47) else { throw ProjectFileWriteAccessError.invalidSelection }
            return Data(bytes: pointer, count: count)
        }
        return try bytes.split(separator: 47).map { try ProjectRawName(bytes: Data($0)).bytes }
    }

    func sourceURL(under projectRootURL: URL,
                   relativePath: ProjectRelativePath) throws -> URL {
        var path = try projectRootURL.withUnsafeFileSystemRepresentation { pointer -> Data in
            guard let pointer else { throw ProjectFileWriteAccessError.invalidSelection }
            let count = strnlen(pointer, ProjectLimits.maximumRelativePathBytes + 1)
            guard count > 1, count <= ProjectLimits.maximumRelativePathBytes,
                  pointer.pointee == CChar(47) else {
                throw ProjectFileWriteAccessError.invalidSelection
            }
            return Data(bytes: pointer, count: count)
        }
        while path.count > 1, path.last == 47 { path.removeLast() }
        for component in relativePath.components {
            guard path.count <= Int.max - component.bytes.count - 1 else {
                throw ProjectFileWriteAccessError.invalidSelection
            }
            path.append(47)
            path.append(component.bytes)
        }
        let created = path.withUnsafeBytes { raw in
            CFURLCreateFromFileSystemRepresentation(
                nil,
                raw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                path.count,
                false)
        }
        guard let created else { throw ProjectFileWriteAccessError.invalidSelection }
        return created as URL
    }

    func metadata(of descriptor: Int32) throws -> ProjectFileWriteAccessMetadata {
        var value = Darwin.stat()
        guard Darwin.fstat(descriptor, &value) == 0 else { throw Self.failure() }
        return try ProjectFileWriteAccessMetadata(value)
    }

    func metadata(at name: Data, in parent: Int32) throws -> ProjectFileWriteAccessMetadata {
        var value = Darwin.stat()
        let result = try Self.withName(name) { Darwin.fstatat(parent, $0, &value, AT_SYMLINK_NOFOLLOW) }
        guard result == 0 else { throw Self.failure() }
        return try ProjectFileWriteAccessMetadata(value)
    }

    func isLocalAPFS(_ descriptor: Int32) throws -> Bool {
        var value = statfs()
        guard Darwin.fstatfs(descriptor, &value) == 0 else { throw Self.failure() }
        let type = withUnsafeBytes(of: value.f_fstypename) { Data($0.prefix { $0 != 0 }) }
        return type == Data("apfs".utf8) && value.f_flags & UInt32(MNT_LOCAL) != 0
    }

    func duplicateDirectory(_ descriptor: Int32) throws -> Int32 {
        let result = Darwin.fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard result >= 0 else { throw Self.failure() }
        return result
    }

    func openProjectDirectory(_ url: URL,
                              permit: ProjectFileWriteAccessAdmissionPermit) throws -> Int32 {
        defer { withExtendedLifetime(permit) {} }
        let result = try url.withUnsafeFileSystemRepresentation { pointer -> Int32 in
            guard let pointer else { throw ProjectFileWriteAccessError.invalidSelection }
            return Darwin.open(pointer, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard result >= 0 else { throw Self.failure() }
        return result
    }

    func openDirectory(at name: Data, in parent: Int32) throws -> Int32 {
        let result = try Self.withName(name) {
            Darwin.openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard result >= 0 else { throw Self.failure() }
        return result
    }

    func openFile(at name: Data, in parent: Int32,
                  permit: ProjectFileWriteAccessAdmissionPermit) throws -> Int32 {
        defer { withExtendedLifetime(permit) {} }
        // The fresh project-folder scope is exercised with the access mode S2 will
        // require. Merely opening O_RDWR does not modify content or metadata.
        let result = try Self.withName(name) {
            Darwin.openat(parent, $0, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard result >= 0 else { throw Self.failure() }
        return result
    }

    func close(_ descriptor: Int32) { _ = Darwin.close(descriptor) }

    private static func withName<T>(_ name: Data, _ body: (UnsafePointer<CChar>) -> T) throws -> T {
        _ = try ProjectRawName(bytes: name)
        let terminated = name.map { CChar(bitPattern: $0) } + [0]
        return terminated.withUnsafeBufferPointer { body($0.baseAddress!) }
    }

    private static func failure() -> ProjectFileWriteAccessError {
        switch errno {
        case EMFILE, ENFILE: .descriptorLimit
        case ELOOP, ENOENT, ENOTDIR, ESTALE: .changed
        default: .changed
        }
    }
}

/// Exact owned parent/file descriptors. Reservations are acquired before each
/// open and are released only after the corresponding descriptor closes.
final class ProjectFileWriteAccessTarget: @unchecked Sendable {
    let parentDescriptor: Int32
    let fileDescriptor: Int32
    let parentIdentity: ProjectDescriptorIdentity
    let fileIdentity: ProjectDescriptorIdentity
    let leaf: ProjectRawName
    private let parent: OwnedDescriptor
    private let file: OwnedDescriptor
    private let fileSystem: any ProjectFileWriteAccessFileSystem
    private let rootDescriptor: Int32
    private let rootIdentity: ProjectFileIdentity
    private let relativeComponents: [Data]
    private let ancestry: [ProjectFileWriteAccessMetadata]
    private let budget: ProjectResourceBudget
    private let lock = NSLock()
    private var closed = false

    static func open(rootDescriptor: Int32, rootIdentity: ProjectFileIdentity,
                     source: EditorSourceBinding,
                     budget: ProjectResourceBudget,
                     fileSystem: any ProjectFileWriteAccessFileSystem,
                     permit: ProjectFileWriteAccessAdmissionPermit) throws -> ProjectFileWriteAccessTarget {
        defer { withExtendedLifetime(permit) {} }
        let relative = source.relativePath.components.map(\.bytes)
        guard !relative.isEmpty else {
            throw ProjectFileWriteAccessError.invalidSelection
        }

        let root = try fileSystem.metadata(of: rootDescriptor)
        guard root.identity.isDirectory, root.identity.fileIdentity == rootIdentity,
              root.identity.fileIdentity == source.rootIdentity else {
            throw ProjectFileWriteAccessError.changed
        }
        guard try fileSystem.isLocalAPFS(rootDescriptor) else {
            throw ProjectFileWriteAccessError.unsupportedVolume
        }

        var capturedAncestry = [root]
        var parent = try OwnedDescriptor.duplicate(rootDescriptor, budget: budget, fileSystem: fileSystem)
        do {
            for component in relative.dropLast() {
                let linked = try fileSystem.metadata(at: component, in: parent.descriptor)
                guard linked.identity.isDirectory, linked.identity.device == root.identity.device,
                      linked.flags & UInt32(SF_DATALESS) == 0 else {
                    throw ProjectFileWriteAccessError.changed
                }
                let next = try OwnedDescriptor.openDirectory(at: component, in: parent.descriptor,
                                                             budget: budget, fileSystem: fileSystem)
                let actual = try fileSystem.metadata(of: next.descriptor)
                guard actual == linked else { throw ProjectFileWriteAccessError.changed }
                capturedAncestry.append(actual)
                parent.close()
                parent = next
            }

            let parentMetadata = try fileSystem.metadata(of: parent.descriptor)
            guard parentMetadata.identity.isDirectory,
                  parentMetadata.identity.device == root.identity.device,
                  try fileSystem.isLocalAPFS(parent.descriptor) else {
                throw ProjectFileWriteAccessError.unsupportedVolume
            }
            let leaf = try ProjectRawName(bytes: relative.last!)
            let linkedFile = try fileSystem.metadata(at: leaf.bytes, in: parent.descriptor)
            try requireSourceFile(linkedFile, source: source, rootDevice: root.identity.device)
            let file = try OwnedDescriptor.openFile(at: leaf.bytes, in: parent.descriptor,
                                                    budget: budget, fileSystem: fileSystem,
                                                    permit: permit)
            do {
                let actualFile = try fileSystem.metadata(of: file.descriptor)
                try requireSourceFile(actualFile, source: source, rootDevice: root.identity.device)
                guard actualFile == linkedFile,
                      try fileSystem.metadata(at: leaf.bytes, in: parent.descriptor) == actualFile,
                      try fileSystem.metadata(of: parent.descriptor) == parentMetadata else {
                    throw ProjectFileWriteAccessError.changed
                }
                return ProjectFileWriteAccessTarget(parent: parent, file: file,
                    parentIdentity: parentMetadata.identity, fileIdentity: actualFile.identity,
                    leaf: leaf, fileSystem: fileSystem, rootDescriptor: rootDescriptor,
                    rootIdentity: rootIdentity, relativeComponents: relative,
                    ancestry: capturedAncestry, budget: budget, permit: permit)
            } catch {
                file.close()
                throw error
            }
        } catch {
            parent.close()
            throw error
        }
    }

    private init(parent: OwnedDescriptor, file: OwnedDescriptor,
                 parentIdentity: ProjectDescriptorIdentity, fileIdentity: ProjectDescriptorIdentity,
                 leaf: ProjectRawName, fileSystem: any ProjectFileWriteAccessFileSystem,
                 rootDescriptor: Int32, rootIdentity: ProjectFileIdentity,
                 relativeComponents: [Data], ancestry: [ProjectFileWriteAccessMetadata],
                 budget: ProjectResourceBudget, permit: ProjectFileWriteAccessAdmissionPermit) {
        _ = permit
        self.parent = parent; self.file = file; self.parentIdentity = parentIdentity
        self.fileIdentity = fileIdentity; self.leaf = leaf; self.fileSystem = fileSystem
        self.rootDescriptor = rootDescriptor; self.rootIdentity = rootIdentity
        self.relativeComponents = relativeComponents; self.ancestry = ancestry; self.budget = budget
        parentDescriptor = parent.descriptor; fileDescriptor = file.descriptor
    }

    func validate(source: EditorSourceBinding) throws {
        lock.lock(); let isClosed = closed; lock.unlock()
        guard !isClosed else { throw ProjectFileWriteAccessError.closed }
        guard relativeComponents == source.relativePath.components.map(\.bytes),
              rootIdentity == source.rootIdentity,
              let expectedRoot = ancestry.first,
              try fileSystem.metadata(of: rootDescriptor) == expectedRoot,
              expectedRoot.identity.fileIdentity == rootIdentity else {
            throw ProjectFileWriteAccessError.changed
        }
        var walked = try OwnedDescriptor.duplicate(rootDescriptor, budget: budget, fileSystem: fileSystem)
        do {
            for (index, component) in relativeComponents.dropLast().enumerated() {
                let expected = ancestry[index + 1]
                guard try fileSystem.metadata(at: component, in: walked.descriptor) == expected else {
                    throw ProjectFileWriteAccessError.changed
                }
                let next = try OwnedDescriptor.openDirectory(at: component, in: walked.descriptor,
                                                               budget: budget, fileSystem: fileSystem)
                guard try fileSystem.metadata(of: next.descriptor) == expected else {
                    next.close(); throw ProjectFileWriteAccessError.changed
                }
                walked.close(); walked = next
            }
            guard try fileSystem.metadata(of: walked.descriptor).identity == parentIdentity else {
                throw ProjectFileWriteAccessError.changed
            }
        } catch {
            walked.close(); throw error
        }
        walked.close()

        let parent = try fileSystem.metadata(of: parentDescriptor)
        let file = try fileSystem.metadata(of: fileDescriptor)
        guard parent.identity == parentIdentity, parent.identity.isDirectory,
              file.identity == fileIdentity,
              try fileSystem.metadata(at: leaf.bytes, in: parentDescriptor) == file else {
            throw ProjectFileWriteAccessError.changed
        }
        try Self.requireSourceFile(file, source: source, rootDevice: parent.identity.device)
    }

    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        lock.unlock()
        // Close the file before its parent; release descriptor reservations only
        // after the kernel resources are gone.
        file.close(); parent.close()
    }

    deinit { close() }

    private static func requireSourceFile(_ metadata: ProjectFileWriteAccessMetadata,
                                          source: EditorSourceBinding, rootDevice: dev_t) throws {
        guard metadata.identity.fileType == mode_t(S_IFREG) else {
            throw ProjectFileWriteAccessError.notRegularFile
        }
        guard metadata.identity.device == rootDevice else {
            throw ProjectFileWriteAccessError.unsupportedVolume
        }
        guard metadata.linkCount == 1 else { throw ProjectFileWriteAccessError.hardLink }
        guard metadata.flags & UInt32(SF_DATALESS) == 0,
              metadata.byteCount >= 0,
              metadata.byteCount <= EditorTextLimits.maximumFileBytes else {
            throw ProjectFileWriteAccessError.changed
        }
        guard metadata.identity.fileIdentity == source.fileIdentity else {
            throw ProjectFileWriteAccessError.sourceChanged
        }
    }

    private final class OwnedDescriptor: @unchecked Sendable {
        let descriptor: Int32
        private let reservation: ProjectResourceBudget.Reservation
        private let fileSystem: any ProjectFileWriteAccessFileSystem
        private let lock = NSLock()
        private var closed = false

        static func duplicate(_ descriptor: Int32, budget: ProjectResourceBudget,
                              fileSystem: any ProjectFileWriteAccessFileSystem) throws -> OwnedDescriptor {
            try open(budget: budget, fileSystem: fileSystem) { try fileSystem.duplicateDirectory(descriptor) }
        }
        static func openDirectory(at name: Data, in parent: Int32, budget: ProjectResourceBudget,
                                  fileSystem: any ProjectFileWriteAccessFileSystem) throws -> OwnedDescriptor {
            try open(budget: budget, fileSystem: fileSystem) { try fileSystem.openDirectory(at: name, in: parent) }
        }
        static func openFile(at name: Data, in parent: Int32, budget: ProjectResourceBudget,
                             fileSystem: any ProjectFileWriteAccessFileSystem,
                             permit: ProjectFileWriteAccessAdmissionPermit) throws -> OwnedDescriptor {
            try open(budget: budget, fileSystem: fileSystem) {
                try fileSystem.openFile(at: name, in: parent, permit: permit)
            }
        }
        private static func open(budget: ProjectResourceBudget,
                                 fileSystem: any ProjectFileWriteAccessFileSystem,
                                 body: () throws -> Int32) throws -> OwnedDescriptor {
            let reservation: ProjectResourceBudget.Reservation
            do { reservation = try budget.reserve([.init(.fileDescriptor)]) }
            catch { throw ProjectFileWriteAccessError.descriptorLimit }
            do { return OwnedDescriptor(descriptor: try body(), reservation: reservation, fileSystem: fileSystem) }
            catch { reservation.release(); throw error }
        }
        private init(descriptor: Int32, reservation: ProjectResourceBudget.Reservation,
                     fileSystem: any ProjectFileWriteAccessFileSystem) {
            self.descriptor = descriptor; self.reservation = reservation; self.fileSystem = fileSystem
        }
        func close() {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { return }
            closed = true; fileSystem.close(descriptor); reservation.release()
        }
        deinit { close() }
    }
}
