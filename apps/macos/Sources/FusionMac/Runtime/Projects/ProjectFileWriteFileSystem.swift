import Darwin
import Foundation
import FusionCore

enum ProjectFileWriteObservationError: String, Error, Equatable, Sendable {
    case sourceChanged
    case unsupportedSource
    case byteLimit
    case invalidText
    case aclLimit
    case aclInvalid
    case xattrListLimit
    case xattrNameInvalid
    case xattrNameCount
    case xattrValueLimit
    case xattrAggregateLimit
    case xattrChanged
    case protectedMetadata
    case filesystemFailure
}

struct ProjectFileWriteACLEntry: Equatable, Sendable {
    let tag: UInt32
    let qualifier: Data
    let permissions: UInt64
    let flags: UInt32
}

enum ProjectFileWriteACLObservation: Equatable, Sendable {
    case absent
    case present(external: Data, entries: [ProjectFileWriteACLEntry], globalFlags: UInt32)
}

struct ProjectFileWriteSourceMetadata: Equatable, Sendable {
    let mode: UInt16
    let owner: UInt32
    let group: UInt32
    let flags: UInt32
    let acl: ProjectFileWriteACLObservation
    let xattrs: [Data: Data]
}

/// Bounded, inert source state captured by the exact selected-target
/// capability. It carries neither a path nor live filesystem authority.
struct ProjectFileWriteSourceObservation: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    let identity: ProjectDescriptorIdentity
    let byteCount: Int
    let metadata: ProjectFileWriteSourceMetadata
    var description: String { "ProjectFileWriteSourceObservation([redacted])" }
    var debugDescription: String { description }
}

struct ProjectFileWriteObservationStatus: Equatable, Sendable {
    let identity: ProjectDescriptorIdentity
    let byteCount: Int64
    let linkCount: UInt64
    let mode: UInt16
    let owner: UInt32
    let group: UInt32
    let flags: UInt32
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let changedSeconds: Int64
    let changedNanoseconds: Int64

    init(_ value: Darwin.stat) throws {
        identity = try ProjectDescriptorIdentity(metadata: value)
        byteCount = Int64(value.st_size)
        linkCount = UInt64(value.st_nlink)
        mode = UInt16(value.st_mode & 0o7777)
        owner = value.st_uid
        group = value.st_gid
        flags = value.st_flags
        modifiedSeconds = Int64(value.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(value.st_mtimespec.tv_nsec)
        changedSeconds = Int64(value.st_ctimespec.tv_sec)
        changedNanoseconds = Int64(value.st_ctimespec.tv_nsec)
    }
}

protocol ProjectFileWriteObservationFileSystem: Sendable {
    func status(_ descriptor: Int32) throws -> ProjectFileWriteObservationStatus
    func isLocalAPFS(_ descriptor: Int32) throws -> Bool
    func read(_ descriptor: Int32, offset: Int64, maximumByteCount: Int) throws -> Data
    func acl(_ descriptor: Int32, maximumBytes: Int,
             maximumEntries: Int) throws -> ProjectFileWriteACLObservation
    func xattrListSize(_ descriptor: Int32) throws -> Int
    func xattrList(_ descriptor: Int32, byteCount: Int) throws -> Data
    func xattrValueSize(_ descriptor: Int32, name: Data) throws -> Int
    func xattrValue(_ descriptor: Int32, name: Data, byteCount: Int) throws -> Data
}

protocol ProjectFileWriteSourceObserving: Sendable {
    func observe(descriptor: Int32, expectedIdentity: ProjectDescriptorIdentity,
                 baseline: UnsafeRawBufferPointer) throws -> ProjectFileWriteSourceObservation
}

struct ProjectFileWriteSourceObserver: ProjectFileWriteSourceObserving {
    enum Limits {
        static let readChunkBytes = 16_384
        static let aclBytes = 65_536
        static let aclEntries = 128
        static let xattrListBytes = 8_192
        static let xattrNames = 64
        static let xattrNameBytes = Int(XATTR_MAXNAMELEN)
        static let xattrValueBytes = 65_536
        static let xattrAggregateBytes = 262_144
    }

    private let fileSystem: any ProjectFileWriteObservationFileSystem
    private let userID: UInt32
    private let groups: Set<UInt32>

    init(fileSystem: any ProjectFileWriteObservationFileSystem =
            ProjectFileWriteObservationPOSIXFileSystem(),
         userID: UInt32 = UInt32(Darwin.geteuid()),
         groups: Set<UInt32> = ProjectFileWriteSourceObserver.currentGroups()) {
        self.fileSystem = fileSystem
        self.userID = userID
        self.groups = groups
    }

    func observe(descriptor: Int32, expectedIdentity: ProjectDescriptorIdentity,
                 baseline: UnsafeRawBufferPointer) throws -> ProjectFileWriteSourceObservation {
        guard baseline.count <= EditorTextLimits.maximumFileBytes else {
            throw ProjectFileWriteObservationError.byteLimit
        }
        guard Self.isAcceptedUTF8(baseline) else {
            throw ProjectFileWriteObservationError.invalidText
        }
        let initial = try translated { try fileSystem.status(descriptor) }
        guard initial.identity == expectedIdentity,
              initial.identity.fileType == mode_t(S_IFREG),
              initial.linkCount == 1,
              initial.byteCount >= 0,
              initial.byteCount <= EditorTextLimits.maximumFileBytes,
              initial.owner == userID,
              groups.contains(initial.group),
              initial.mode & UInt16(S_ISUID | S_ISGID | S_ISVTX) == 0,
              initial.flags == 0 else {
            throw ProjectFileWriteObservationError.unsupportedSource
        }
        guard try translated({ try fileSystem.isLocalAPFS(descriptor) }) else {
            throw ProjectFileWriteObservationError.unsupportedSource
        }

        guard initial.byteCount == baseline.count else {
            throw ProjectFileWriteObservationError.sourceChanged
        }

        var offset = 0
        while offset < baseline.count {
            let requested = min(Self.Limits.readChunkBytes, baseline.count - offset)
            let bytes = try translated {
                try fileSystem.read(descriptor, offset: Int64(offset),
                                    maximumByteCount: requested)
            }
            guard bytes.count == requested else {
                throw ProjectFileWriteObservationError.sourceChanged
            }
            let matches = bytes.withUnsafeBytes { observed in
                guard let observedBase = observed.baseAddress,
                      let baselineBase = baseline.baseAddress else { return requested == 0 }
                return memcmp(observedBase, baselineBase.advanced(by: offset), requested) == 0
            }
            guard matches else { throw ProjectFileWriteObservationError.sourceChanged }
            offset += requested
        }
        let afterPayload = try translated { try fileSystem.status(descriptor) }
        guard afterPayload == initial else {
            throw ProjectFileWriteObservationError.sourceChanged
        }

        let acl = try translated {
            try fileSystem.acl(descriptor, maximumBytes: Self.Limits.aclBytes,
                               maximumEntries: Self.Limits.aclEntries)
        }
        try Self.validate(acl)
        guard try translated({ try fileSystem.status(descriptor) }) == initial else {
            throw ProjectFileWriteObservationError.sourceChanged
        }

        let xattrs = try readXattrs(descriptor)
        guard try translated({ try fileSystem.status(descriptor) }) == initial else {
            throw ProjectFileWriteObservationError.sourceChanged
        }
        return ProjectFileWriteSourceObservation(
            identity: initial.identity,
            byteCount: baseline.count,
            metadata: ProjectFileWriteSourceMetadata(
                mode: initial.mode, owner: initial.owner, group: initial.group,
                flags: initial.flags, acl: acl, xattrs: xattrs))
    }

    private func readXattrs(_ descriptor: Int32) throws -> [Data: Data] {
        let firstSize = try translated { try fileSystem.xattrListSize(descriptor) }
        guard firstSize >= 0, firstSize <= Self.Limits.xattrListBytes else {
            throw ProjectFileWriteObservationError.xattrListLimit
        }
        let first = try translated { try fileSystem.xattrList(descriptor, byteCount: firstSize) }
        guard first.count == firstSize else {
            throw ProjectFileWriteObservationError.xattrChanged
        }
        // macOS owns provenance; never read its value for reproduction.
        let names = try Self.parseNames(first).filter {
            $0 != NativeAgentFileMetadata.systemProvenanceAttribute
        }
        guard !names.contains(Data("com.apple.ResourceFork".utf8)),
              !names.contains(Data("com.apple.decmpfs".utf8)) else {
            throw ProjectFileWriteObservationError.protectedMetadata
        }
        guard try translated({ try fileSystem.xattrListSize(descriptor) }) == firstSize,
              try translated({ try fileSystem.xattrList(descriptor, byteCount: firstSize) }) == first else {
            throw ProjectFileWriteObservationError.xattrChanged
        }

        var sizes = [Data: Int]()
        sizes.reserveCapacity(names.count)
        var aggregate = 0
        for name in names {
            let size = try translated { try fileSystem.xattrValueSize(descriptor, name: name) }
            guard size >= 0, size <= Self.Limits.xattrValueBytes else {
                throw ProjectFileWriteObservationError.xattrValueLimit
            }
            let (next, overflow) = aggregate.addingReportingOverflow(size)
            guard !overflow, next <= Self.Limits.xattrAggregateBytes else {
                throw ProjectFileWriteObservationError.xattrAggregateLimit
            }
            aggregate = next
            sizes[name] = size
        }

        var result = [Data: Data]()
        result.reserveCapacity(names.count)
        for name in names {
            let size = sizes[name]!
            let value = try translated {
                try fileSystem.xattrValue(descriptor, name: name, byteCount: size)
            }
            guard value.count == size,
                  try translated({ try fileSystem.xattrValueSize(descriptor, name: name) }) == size else {
                throw ProjectFileWriteObservationError.xattrChanged
            }
            result[name] = value
        }
        guard try translated({ try fileSystem.xattrListSize(descriptor) }) == firstSize,
              try translated({ try fileSystem.xattrList(descriptor, byteCount: firstSize) }) == first else {
            throw ProjectFileWriteObservationError.xattrChanged
        }
        return result
    }

    private static func validate(_ acl: ProjectFileWriteACLObservation) throws {
        guard case .present(let external, let entries, let globalFlags) = acl else { return }
        guard !entries.isEmpty, entries.count <= Limits.aclEntries,
              !external.isEmpty, external.count <= Limits.aclBytes,
              globalFlags & ~ACLPolicy.globalFlags == 0 else {
            throw ProjectFileWriteObservationError.aclLimit
        }
        for entry in entries {
            guard ACLPolicy.tags.contains(entry.tag),
                  entry.qualifier.count == MemoryLayout<uuid_t>.size,
                  entry.permissions & ~ACLPolicy.permissions == 0,
                  entry.flags & ~ACLPolicy.entryFlags == 0 else {
                throw ProjectFileWriteObservationError.aclInvalid
            }
        }
    }

    private static func parseNames(_ data: Data) throws -> [Data] {
        guard !data.isEmpty else { return [] }
        guard data.last == 0 else {
            throw ProjectFileWriteObservationError.xattrNameInvalid
        }
        var names = [Data]()
        names.reserveCapacity(min(8, Limits.xattrNames))
        var start = data.startIndex
        for index in data.indices where data[index] == 0 {
            let slice = data[start..<index]
            guard !slice.isEmpty, slice.count <= Limits.xattrNameBytes else {
                throw ProjectFileWriteObservationError.xattrNameInvalid
            }
            guard names.count < Limits.xattrNames else {
                throw ProjectFileWriteObservationError.xattrNameCount
            }
            names.append(Data(slice))
            start = data.index(after: index)
        }
        guard start == data.endIndex, Set(names).count == names.count else {
            throw ProjectFileWriteObservationError.xattrNameInvalid
        }
        return names
    }

    private func translated<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let error as ProjectFileWriteObservationError { throw error }
        catch { throw ProjectFileWriteObservationError.filesystemFailure }
    }

    private static func isAcceptedUTF8(_ bytes: UnsafeRawBufferPointer) -> Bool {
        let values = bytes.bindMemory(to: UInt8.self)
        var index = values.count >= 3 && values[0] == 0xEF
            && values[1] == 0xBB && values[2] == 0xBF ? 3 : 0
        while index < values.count {
            let first = values[index]
            if first <= 0x7F { index += 1; continue }
            if first >= 0xC2 && first <= 0xDF {
                guard index + 1 < values.count, continuation(values[index + 1]) else { return false }
                index += 2; continue
            }
            if first >= 0xE0 && first <= 0xEF {
                guard index + 2 < values.count,
                      continuation(values[index + 1]), continuation(values[index + 2]) else {
                    return false
                }
                if first == 0xE0 && values[index + 1] < 0xA0 { return false }
                if first == 0xED && values[index + 1] > 0x9F { return false }
                index += 3; continue
            }
            if first >= 0xF0 && first <= 0xF4 {
                guard index + 3 < values.count,
                      continuation(values[index + 1]), continuation(values[index + 2]),
                      continuation(values[index + 3]) else { return false }
                if first == 0xF0 && values[index + 1] < 0x90 { return false }
                if first == 0xF4 && values[index + 1] > 0x8F { return false }
                index += 4; continue
            }
            return false
        }
        return true
    }

    private static func continuation(_ byte: UInt8) -> Bool {
        byte >= 0x80 && byte <= 0xBF
    }

    private static func currentGroups() -> Set<UInt32> {
        var count = Darwin.getgroups(0, nil)
        var values = [gid_t](repeating: 0, count: Swift.max(0, Int(count)))
        if count > 0 { count = Darwin.getgroups(count, &values) }
        let validCount = Swift.max(0, Int(count))
        var result = Set<UInt32>()
        for index in 0..<Swift.min(validCount, values.count) {
            result.insert(UInt32(values[index]))
        }
        result.insert(UInt32(Darwin.getegid()))
        return result
    }

    private enum ACLPolicy {
        static let tags = Set([
            UInt32(ACL_EXTENDED_ALLOW.rawValue), UInt32(ACL_EXTENDED_DENY.rawValue),
        ])
        static let globalFlags = UInt32(ACL_FLAG_DEFER_INHERIT.rawValue)
            | UInt32(ACL_FLAG_NO_INHERIT.rawValue)
        static let entryFlags = UInt32(ACL_ENTRY_INHERITED.rawValue)
            | UInt32(ACL_ENTRY_FILE_INHERIT.rawValue)
            | UInt32(ACL_ENTRY_DIRECTORY_INHERIT.rawValue)
            | UInt32(ACL_ENTRY_LIMIT_INHERIT.rawValue)
            | UInt32(ACL_ENTRY_ONLY_INHERIT.rawValue)
        static let permissions = UInt64(ACL_READ_DATA.rawValue)
            | UInt64(ACL_WRITE_DATA.rawValue)
            | UInt64(ACL_EXECUTE.rawValue)
            | UInt64(ACL_DELETE.rawValue)
            | UInt64(ACL_APPEND_DATA.rawValue)
            | UInt64(ACL_DELETE_CHILD.rawValue)
            | UInt64(ACL_READ_ATTRIBUTES.rawValue)
            | UInt64(ACL_WRITE_ATTRIBUTES.rawValue)
            | UInt64(ACL_READ_EXTATTRIBUTES.rawValue)
            | UInt64(ACL_WRITE_EXTATTRIBUTES.rawValue)
            | UInt64(ACL_READ_SECURITY.rawValue)
            | UInt64(ACL_WRITE_SECURITY.rawValue)
            | UInt64(ACL_CHANGE_OWNER.rawValue)
            | UInt64(ACL_SYNCHRONIZE.rawValue)
    }
}

struct ProjectFileWriteObservationPOSIXFileSystem: ProjectFileWriteObservationFileSystem {
    func status(_ descriptor: Int32) throws -> ProjectFileWriteObservationStatus {
        var value = Darwin.stat()
        guard Darwin.fstat(descriptor, &value) == 0 else { throw failure() }
        return try ProjectFileWriteObservationStatus(value)
    }

    func isLocalAPFS(_ descriptor: Int32) throws -> Bool {
        var value = statfs()
        guard Darwin.fstatfs(descriptor, &value) == 0 else { throw failure() }
        let type = withUnsafeBytes(of: value.f_fstypename) { Data($0.prefix { $0 != 0 }) }
        return type == Data("apfs".utf8) && value.f_flags & UInt32(MNT_LOCAL) != 0
    }

    func read(_ descriptor: Int32, offset: Int64, maximumByteCount: Int) throws -> Data {
        guard maximumByteCount >= 0,
              maximumByteCount <= ProjectFileWriteSourceObserver.Limits.readChunkBytes else {
            throw ProjectFileWriteObservationError.byteLimit
        }
        var bytes = Data(count: maximumByteCount)
        let result = bytes.withUnsafeMutableBytes {
            Darwin.pread(descriptor, $0.baseAddress, maximumByteCount, off_t(offset))
        }
        guard result >= 0 else { throw failure() }
        bytes.count = result
        return bytes
    }

    func acl(_ descriptor: Int32, maximumBytes: Int,
             maximumEntries: Int) throws -> ProjectFileWriteACLObservation {
        errno = 0
        guard let acl = Darwin.acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT { return .absent }
            throw failure()
        }
        defer { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }
        return try observeACL(acl, maximumBytes: maximumBytes,
                              maximumEntries: maximumEntries)
    }

    /// Kept descriptor-free so the native ACL decoder can be exercised directly.
    /// The returned value is inert and bounded; the pointer remains caller-owned.
    func observeACL(_ acl: acl_t, maximumBytes: Int,
                    maximumEntries: Int) throws -> ProjectFileWriteACLObservation {
        guard let validation = Darwin.acl_dup(acl) else { throw failure() }
        defer { Darwin.acl_free(UnsafeMutableRawPointer(validation)) }
        guard Darwin.acl_valid(validation) == 0 else {
            throw ProjectFileWriteObservationError.aclInvalid
        }
        let externalSize = Darwin.acl_size(acl)
        guard externalSize > 0, externalSize <= maximumBytes else {
            throw ProjectFileWriteObservationError.aclLimit
        }
        var external = Data(count: Int(externalSize))
        let copied = external.withUnsafeMutableBytes {
            Darwin.acl_copy_ext_native($0.baseAddress, acl, externalSize)
        }
        guard copied == externalSize else {
            throw ProjectFileWriteObservationError.aclInvalid
        }

        var entries = [ProjectFileWriteACLEntry]()
        entries.reserveCapacity(min(8, maximumEntries))
        var entry: acl_entry_t?
        var selector = Int32(ACL_FIRST_ENTRY.rawValue)
        while true {
            errno = 0
            let result = Darwin.acl_get_entry(acl, selector, &entry)
            if result == 0 {
                guard entries.count < maximumEntries, let entry else {
                    throw ProjectFileWriteObservationError.aclLimit
                }
                entries.append(try readEntry(entry))
                selector = Int32(ACL_NEXT_ENTRY.rawValue)
                continue
            }
            guard result == -1, errno == EINVAL else { throw failure() }
            break
        }
        guard !entries.isEmpty else { throw ProjectFileWriteObservationError.aclInvalid }
        let globalFlags = try flags(UnsafeMutableRawPointer(acl), candidates: Self.globalFlags)
        let canonical = try canonicalACL(entries: entries, globalFlags: globalFlags)
        defer { Darwin.acl_free(UnsafeMutableRawPointer(canonical)) }
        let canonicalSize = Darwin.acl_size(canonical)
        guard canonicalSize == externalSize else {
            throw ProjectFileWriteObservationError.aclInvalid
        }
        var canonicalExternal = Data(count: Int(canonicalSize))
        let canonicalCount = canonicalExternal.withUnsafeMutableBytes {
            Darwin.acl_copy_ext_native($0.baseAddress, canonical, canonicalSize)
        }
        guard canonicalCount == canonicalSize, canonicalExternal == external else {
            throw ProjectFileWriteObservationError.aclInvalid
        }
        return .present(external: external, entries: entries, globalFlags: globalFlags)
    }

    func xattrListSize(_ descriptor: Int32) throws -> Int {
        let result = Darwin.flistxattr(descriptor, nil, 0, 0)
        guard result >= 0 else { throw failure() }
        return result
    }

    func xattrList(_ descriptor: Int32, byteCount: Int) throws -> Data {
        guard byteCount >= 0,
              byteCount <= ProjectFileWriteSourceObserver.Limits.xattrListBytes else {
            throw ProjectFileWriteObservationError.xattrListLimit
        }
        guard byteCount > 0 else { return Data() }
        var bytes = Data(count: byteCount)
        let result = bytes.withUnsafeMutableBytes {
            Darwin.flistxattr(descriptor,
                $0.bindMemory(to: CChar.self).baseAddress, byteCount, 0)
        }
        guard result >= 0 else {
            if errno == ERANGE { throw ProjectFileWriteObservationError.xattrChanged }
            throw failure()
        }
        guard result == byteCount else { throw ProjectFileWriteObservationError.xattrChanged }
        return bytes
    }

    func xattrValueSize(_ descriptor: Int32, name: Data) throws -> Int {
        try withName(name) {
            let result = Darwin.fgetxattr(descriptor, $0, nil, 0, 0, 0)
            guard result >= 0 else { throw failure() }
            return result
        }
    }

    func xattrValue(_ descriptor: Int32, name: Data, byteCount: Int) throws -> Data {
        guard byteCount >= 0,
              byteCount <= ProjectFileWriteSourceObserver.Limits.xattrValueBytes else {
            throw ProjectFileWriteObservationError.xattrValueLimit
        }
        return try withName(name) { pointer in
            if byteCount == 0 {
                guard Darwin.fgetxattr(descriptor, pointer, nil, 0, 0, 0) == 0 else {
                    throw ProjectFileWriteObservationError.xattrChanged
                }
                return Data()
            }
            var bytes = Data(count: byteCount)
            let result = bytes.withUnsafeMutableBytes {
                Darwin.fgetxattr(descriptor, pointer, $0.baseAddress, byteCount, 0, 0)
            }
            guard result >= 0 else {
                if errno == ERANGE { throw ProjectFileWriteObservationError.xattrChanged }
                throw failure()
            }
            guard result == byteCount else {
                throw ProjectFileWriteObservationError.xattrChanged
            }
            return bytes
        }
    }

    private func readEntry(_ entry: acl_entry_t) throws -> ProjectFileWriteACLEntry {
        var tag = ACL_UNDEFINED_TAG
        guard Darwin.acl_get_tag_type(entry, &tag) == 0,
              let qualifier = Darwin.acl_get_qualifier(entry) else { throw failure() }
        defer { Darwin.acl_free(qualifier) }
        var permissions: acl_permset_mask_t = 0
        guard Darwin.acl_get_permset_mask_np(entry, &permissions) == 0 else { throw failure() }
        return ProjectFileWriteACLEntry(
            tag: UInt32(tag.rawValue),
            qualifier: Data(bytes: qualifier, count: MemoryLayout<uuid_t>.size),
            permissions: UInt64(permissions),
            flags: try flags(UnsafeMutableRawPointer(entry), candidates: Self.entryFlags))
    }

    private func canonicalACL(entries: [ProjectFileWriteACLEntry],
                              globalFlags: UInt32) throws -> acl_t {
        guard entries.count <= Int(Int32.max),
              let initial = Darwin.acl_init(Int32(entries.count)) else { throw failure() }
        var acl: acl_t? = initial
        do {
            for value in entries {
                var entry: acl_entry_t?
                guard Darwin.acl_create_entry(&acl, &entry) == 0, let entry,
                      Darwin.acl_set_tag_type(entry, acl_tag_t(value.tag)) == 0,
                      value.qualifier.count == MemoryLayout<uuid_t>.size,
                      value.qualifier.withUnsafeBytes({
                          Darwin.acl_set_qualifier(entry, $0.baseAddress)
                      }) == 0,
                      Darwin.acl_set_permset_mask_np(
                          entry, acl_permset_mask_t(value.permissions)) == 0 else {
                    throw ProjectFileWriteObservationError.aclInvalid
                }
                try setFlags(UnsafeMutableRawPointer(entry), value: value.flags,
                             candidates: Self.entryFlags)
            }
            guard let acl else { throw ProjectFileWriteObservationError.aclInvalid }
            try setFlags(UnsafeMutableRawPointer(acl), value: globalFlags,
                         candidates: Self.globalFlags)
            guard Darwin.acl_valid(acl) == 0 else {
                throw ProjectFileWriteObservationError.aclInvalid
            }
            return acl
        } catch {
            if let acl { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }
            throw error
        }
    }

    private func setFlags(_ object: UnsafeMutableRawPointer, value: UInt32,
                          candidates: [acl_flag_t]) throws {
        let allowed = candidates.reduce(UInt32(0)) { $0 | UInt32($1.rawValue) }
        guard value & ~allowed == 0 else {
            throw ProjectFileWriteObservationError.aclInvalid
        }
        var set: acl_flagset_t?
        guard Darwin.acl_get_flagset_np(object, &set) == 0, let set,
              Darwin.acl_clear_flags_np(set) == 0 else { throw failure() }
        for candidate in candidates where value & UInt32(candidate.rawValue) != 0 {
            guard Darwin.acl_add_flag_np(set, candidate) == 0 else { throw failure() }
        }
        guard Darwin.acl_set_flagset_np(object, set) == 0 else { throw failure() }
    }

    private func flags(_ object: UnsafeMutableRawPointer,
                       candidates: [acl_flag_t]) throws -> UInt32 {
        var set: acl_flagset_t?
        guard Darwin.acl_get_flagset_np(object, &set) == 0, let set else { throw failure() }
        var result: UInt32 = 0
        for candidate in candidates {
            let present = Darwin.acl_get_flag_np(set, candidate)
            guard present >= 0 else { throw failure() }
            if present == 1 { result |= UInt32(candidate.rawValue) }
        }
        return result
    }

    private func withName<T>(_ name: Data,
                             _ body: (UnsafePointer<CChar>) throws -> T) throws -> T {
        guard !name.isEmpty,
              name.count <= ProjectFileWriteSourceObserver.Limits.xattrNameBytes,
              !name.contains(0) else {
            throw ProjectFileWriteObservationError.xattrNameInvalid
        }
        let terminated = name.map { CChar(bitPattern: $0) } + [0]
        return try terminated.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }

    private func failure() -> ProjectFileWriteObservationError { .filesystemFailure }

    private static let globalFlags: [acl_flag_t] = [
        ACL_FLAG_DEFER_INHERIT, ACL_FLAG_NO_INHERIT,
    ]
    private static let entryFlags: [acl_flag_t] = [
        ACL_ENTRY_INHERITED, ACL_ENTRY_FILE_INHERIT,
        ACL_ENTRY_DIRECTORY_INHERIT, ACL_ENTRY_LIMIT_INHERIT,
        ACL_ENTRY_ONLY_INHERIT,
    ]
}
