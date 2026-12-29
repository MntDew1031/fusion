import CryptoKit
import Darwin
import Foundation
import FusionCore

enum ProjectFileWriteRecoveryRecordError: String, Error, Equatable, Sendable {
    case oversized
    case truncated
    case invalidWire
    case invalidSemantic
    case unsupportedSchema
    case checksumMismatch
    case noncanonical
    case invalidGraph
}

struct ProjectFileWriteSourceContractXattr: Equatable, Sendable {
    let name: Data
    let value: Data
}

enum ProjectFileWriteSourceContractACL: Equatable, Sendable {
    case absent
    case present(entries: [ProjectFileWriteACLEntry], globalFlags: UInt32)
}

struct ProjectFileWriteSourceContractMetadata: Equatable, Sendable {
    let mode: UInt16
    let owner: UInt32
    let group: UInt32
    let flags: UInt32
    let acl: ProjectFileWriteSourceContractACL
    let xattrs: [ProjectFileWriteSourceContractXattr]

    /// Keep historical wire data intact for checksum/graph validation, but do
    /// not reproduce or compare the system-managed provenance value.
    var reproducibleXattrs: [ProjectFileWriteSourceContractXattr] {
        xattrs.filter { $0.name != NativeAgentFileMetadata.systemProvenanceAttribute }
    }
}

/// Inert, bounded recovery input. It contains no URL, descriptor or filesystem
/// authority and is the sole decoded form of source-contract.bin.
struct ProjectFileWriteSourceContract: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    let path: ProjectRelativePath
    let metadata: ProjectFileWriteSourceContractMetadata
    var description: String { "ProjectFileWriteSourceContract([redacted])" }
    var debugDescription: String { description }
}

enum ProjectFileWriteSourceContractCodec {
    static let magic = Data("FUSSC001".utf8)
    static let schemaVersion: UInt16 = 1
    static let maximumEncodedByteCount = 393_216
    static let exactMaximumShapeByteCount = 291_603
    static let exactMaximumShapeHeadroom = 101_613

    private static let checksumByteCount = 32
    private static let metadataPayloadByteCount = 14
    private static let aclHeaderByteCount = 7
    private static let aclEntryByteCount = 34
    private static let maximumACLCount = 128
    private static let maximumXattrCount = 64
    private static let maximumXattrNameBytes = Int(XATTR_MAXNAMELEN)
    private static let maximumXattrNameAggregateBytes = 8_128
    private static let maximumXattrValueBytes = 65_536
    private static let maximumXattrValueAggregateBytes = 262_144

    static func encode(path: ProjectRelativePath,
                       observation: ProjectFileWriteSourceObservation) throws -> Data {
        let acl: ProjectFileWriteSourceContractACL
        switch observation.metadata.acl {
        case .absent:
            acl = .absent
        case .present(_, let entries, let globalFlags):
            acl = .present(entries: entries, globalFlags: globalFlags)
        }
        let xattrs = observation.metadata.xattrs.map {
            ProjectFileWriteSourceContractXattr(name: $0.key, value: $0.value)
        }.sorted { rawLess($0.name, $1.name) }
        return try encode(ProjectFileWriteSourceContract(
            path: path,
            metadata: ProjectFileWriteSourceContractMetadata(
                mode: observation.metadata.mode,
                owner: observation.metadata.owner,
                group: observation.metadata.group,
                flags: observation.metadata.flags,
                acl: acl,
                xattrs: xattrs)))
    }

    static func encode(_ contract: ProjectFileWriteSourceContract) throws -> Data {
        try validate(contract)
        var body = Data()
        body.reserveCapacity(min(exactMaximumShapeByteCount, maximumEncodedByteCount))
        body.append(magic)
        append(schemaVersion, to: &body)
        append(UInt16(contract.path.components.count), to: &body)
        append(UInt32(contract.path.rawByteCount), to: &body)
        for component in contract.path.components {
            append(UInt16(component.bytes.count), to: &body)
            body.append(component.bytes)
        }

        append(UInt32(metadataPayloadByteCount), to: &body)
        append(contract.metadata.mode, to: &body)
        append(contract.metadata.owner, to: &body)
        append(contract.metadata.group, to: &body)
        append(contract.metadata.flags, to: &body)

        let aclPayloadLength: Int
        switch contract.metadata.acl {
        case .absent:
            aclPayloadLength = aclHeaderByteCount
        case .present(let entries, _):
            aclPayloadLength = aclHeaderByteCount + entries.count * aclEntryByteCount
        }
        append(UInt32(aclPayloadLength), to: &body)
        switch contract.metadata.acl {
        case .absent:
            body.append(0)
            append(UInt32(0), to: &body)
            append(UInt16(0), to: &body)
        case .present(let entries, let globalFlags):
            body.append(1)
            append(globalFlags, to: &body)
            append(UInt16(entries.count), to: &body)
            for entry in entries {
                append(entry.tag, to: &body)
                append(UInt16(entry.qualifier.count), to: &body)
                body.append(entry.qualifier)
                append(entry.permissions, to: &body)
                append(entry.flags, to: &body)
            }
        }

        var xattrPayloadLength = 2
        for xattr in contract.metadata.xattrs {
            xattrPayloadLength += 6 + xattr.name.count + xattr.value.count
        }
        append(UInt32(xattrPayloadLength), to: &body)
        append(UInt16(contract.metadata.xattrs.count), to: &body)
        for xattr in contract.metadata.xattrs {
            append(UInt16(xattr.name.count), to: &body)
            append(UInt32(xattr.value.count), to: &body)
            body.append(xattr.name)
            body.append(xattr.value)
        }

        guard body.count <= maximumEncodedByteCount - checksumByteCount else {
            throw ProjectFileWriteRecoveryRecordError.oversized
        }
        body.append(contentsOf: SHA256.hash(data: body))
        guard body.count <= maximumEncodedByteCount else {
            throw ProjectFileWriteRecoveryRecordError.oversized
        }
        return body
    }

    static func decode(_ data: Data) throws -> ProjectFileWriteSourceContract {
        guard data.count <= maximumEncodedByteCount else {
            throw ProjectFileWriteRecoveryRecordError.oversized
        }
        guard data.count >= magic.count + 2 + 2 + 4 + checksumByteCount else {
            throw ProjectFileWriteRecoveryRecordError.truncated
        }
        let bodyEnd = data.count - checksumByteCount
        let expectedChecksum = Data(data[bodyEnd..<data.count])
        let actualChecksum = Data(SHA256.hash(data: data[..<bodyEnd]))
        guard expectedChecksum == actualChecksum else {
            throw ProjectFileWriteRecoveryRecordError.checksumMismatch
        }

        var reader = BinaryReader(data: data, range: 0..<bodyEnd)
        guard try reader.readData(count: magic.count) == magic else {
            throw ProjectFileWriteRecoveryRecordError.invalidWire
        }
        guard try reader.readUInt16() == schemaVersion else {
            throw ProjectFileWriteRecoveryRecordError.unsupportedSchema
        }
        let componentCount = Int(try reader.readUInt16())
        let declaredPathBytes = Int(try reader.readUInt32())
        guard (1...ProjectLimits.maximumPathDepth).contains(componentCount),
              (1...ProjectLimits.maximumRelativePathBytes).contains(declaredPathBytes) else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
        var components = [ProjectRawName]()
        components.reserveCapacity(componentCount)
        var actualPathBytes = 0
        for _ in 0..<componentCount {
            let count = Int(try reader.readUInt16())
            guard count > 0, count <= ProjectLimits.maximumNameBytes,
                  actualPathBytes <= declaredPathBytes - count else {
                throw ProjectFileWriteRecoveryRecordError.invalidSemantic
            }
            let bytes = try reader.readData(count: count)
            do { components.append(try ProjectRawName(bytes: bytes)) }
            catch { throw ProjectFileWriteRecoveryRecordError.invalidSemantic }
            actualPathBytes += count
        }
        guard actualPathBytes == declaredPathBytes else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
        let path: ProjectRelativePath
        do { path = try ProjectRelativePath(components: components) }
        catch { throw ProjectFileWriteRecoveryRecordError.invalidSemantic }

        let metadataLength = Int(try reader.readUInt32())
        guard metadataLength == metadataPayloadByteCount else {
            throw ProjectFileWriteRecoveryRecordError.invalidWire
        }
        let metadataEnd = try reader.boundedEnd(count: metadataLength)
        let mode = try reader.readUInt16()
        let owner = try reader.readUInt32()
        let group = try reader.readUInt32()
        let flags = try reader.readUInt32()
        guard reader.offset == metadataEnd else {
            throw ProjectFileWriteRecoveryRecordError.invalidWire
        }

        let aclLength = Int(try reader.readUInt32())
        guard aclLength >= aclHeaderByteCount,
              aclLength <= aclHeaderByteCount + maximumACLCount * aclEntryByteCount else {
            throw ProjectFileWriteRecoveryRecordError.invalidWire
        }
        let aclEnd = try reader.boundedEnd(count: aclLength)
        let discriminator = try reader.readUInt8()
        let globalFlags = try reader.readUInt32()
        let aclCount = Int(try reader.readUInt16())
        let acl: ProjectFileWriteSourceContractACL
        switch discriminator {
        case 0:
            guard globalFlags == 0, aclCount == 0, aclLength == aclHeaderByteCount else {
                throw ProjectFileWriteRecoveryRecordError.invalidSemantic
            }
            acl = .absent
        case 1:
            guard (1...maximumACLCount).contains(aclCount),
                  aclLength == aclHeaderByteCount + aclCount * aclEntryByteCount else {
                throw ProjectFileWriteRecoveryRecordError.invalidSemantic
            }
            var entries = [ProjectFileWriteACLEntry]()
            entries.reserveCapacity(aclCount)
            for _ in 0..<aclCount {
                let tag = try reader.readUInt32()
                let qualifierLength = Int(try reader.readUInt16())
                guard qualifierLength == 16 else {
                    throw ProjectFileWriteRecoveryRecordError.invalidSemantic
                }
                let qualifier = try reader.readData(count: qualifierLength)
                let permissions = try reader.readUInt64()
                let entryFlags = try reader.readUInt32()
                entries.append(ProjectFileWriteACLEntry(
                    tag: tag, qualifier: qualifier,
                    permissions: permissions, flags: entryFlags))
            }
            acl = .present(entries: entries, globalFlags: globalFlags)
        default:
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
        guard reader.offset == aclEnd else {
            throw ProjectFileWriteRecoveryRecordError.invalidWire
        }

        let xattrLength = Int(try reader.readUInt32())
        guard xattrLength >= 2,
              xattrLength <= 2 + maximumXattrCount * 6
                + maximumXattrNameAggregateBytes + maximumXattrValueAggregateBytes else {
            throw ProjectFileWriteRecoveryRecordError.invalidWire
        }
        let xattrEnd = try reader.boundedEnd(count: xattrLength)
        let xattrCount = Int(try reader.readUInt16())
        guard xattrCount <= maximumXattrCount else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
        var xattrs = [ProjectFileWriteSourceContractXattr]()
        xattrs.reserveCapacity(xattrCount)
        var totalNameBytes = 0
        var totalValueBytes = 0
        for _ in 0..<xattrCount {
            let nameCount = Int(try reader.readUInt16())
            let valueCount = Int(try reader.readUInt32())
            guard (1...maximumXattrNameBytes).contains(nameCount),
                  valueCount <= maximumXattrValueBytes,
                  totalNameBytes <= maximumXattrNameAggregateBytes - nameCount,
                  totalValueBytes <= maximumXattrValueAggregateBytes - valueCount else {
                throw ProjectFileWriteRecoveryRecordError.invalidSemantic
            }
            let name = try reader.readData(count: nameCount)
            guard !name.contains(0), name != Data("com.apple.ResourceFork".utf8),
                  name != Data("com.apple.decmpfs".utf8),
                  xattrs.last.map({ rawLess($0.name, name) }) ?? true else {
                throw ProjectFileWriteRecoveryRecordError.invalidSemantic
            }
            let value = try reader.readData(count: valueCount)
            totalNameBytes += nameCount
            totalValueBytes += valueCount
            xattrs.append(ProjectFileWriteSourceContractXattr(name: name, value: value))
        }
        guard reader.offset == xattrEnd, reader.isAtEnd else {
            throw ProjectFileWriteRecoveryRecordError.invalidWire
        }

        let contract = ProjectFileWriteSourceContract(
            path: path,
            metadata: ProjectFileWriteSourceContractMetadata(
                mode: mode, owner: owner, group: group, flags: flags,
                acl: acl, xattrs: xattrs))
        try validate(contract)
        guard try encode(contract) == data else {
            throw ProjectFileWriteRecoveryRecordError.noncanonical
        }
        return contract
    }

    private static func validate(_ contract: ProjectFileWriteSourceContract) throws {
        guard !contract.path.components.isEmpty,
              contract.path.components.count <= ProjectLimits.maximumPathDepth,
              contract.path.rawByteCount <= ProjectLimits.maximumRelativePathBytes,
              contract.metadata.mode & ~UInt16(0o777) == 0,
              contract.metadata.flags == 0 else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
        switch contract.metadata.acl {
        case .absent:
            break
        case .present(let entries, let globalFlags):
            guard (1...maximumACLCount).contains(entries.count),
                  globalFlags & ~aclGlobalFlags == 0 else {
                throw ProjectFileWriteRecoveryRecordError.invalidSemantic
            }
            for entry in entries {
                guard aclTags.contains(entry.tag), entry.qualifier.count == 16,
                      entry.permissions & ~aclPermissions == 0,
                      entry.flags & ~aclEntryFlags == 0 else {
                    throw ProjectFileWriteRecoveryRecordError.invalidSemantic
                }
            }
        }
        guard contract.metadata.xattrs.count <= maximumXattrCount else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
        var totalNameBytes = 0
        var totalValueBytes = 0
        var priorName: Data?
        for xattr in contract.metadata.xattrs {
            guard (1...maximumXattrNameBytes).contains(xattr.name.count),
                  !xattr.name.contains(0),
                  xattr.name != Data("com.apple.ResourceFork".utf8),
                  xattr.name != Data("com.apple.decmpfs".utf8),
                  xattr.value.count <= maximumXattrValueBytes,
                  priorName.map({ rawLess($0, xattr.name) }) ?? true else {
                throw ProjectFileWriteRecoveryRecordError.invalidSemantic
            }
            totalNameBytes += xattr.name.count
            totalValueBytes += xattr.value.count
            guard totalNameBytes <= maximumXattrNameAggregateBytes,
                  totalValueBytes <= maximumXattrValueAggregateBytes else {
                throw ProjectFileWriteRecoveryRecordError.invalidSemantic
            }
            priorName = xattr.name
        }
    }

    private static func rawLess(_ left: Data, _ right: Data) -> Bool {
        left.lexicographicallyPrecedes(right)
    }

    private static let aclTags = Set([
        UInt32(ACL_EXTENDED_ALLOW.rawValue), UInt32(ACL_EXTENDED_DENY.rawValue),
    ])
    private static let aclGlobalFlags = UInt32(ACL_FLAG_DEFER_INHERIT.rawValue)
        | UInt32(ACL_FLAG_NO_INHERIT.rawValue)
    private static let aclEntryFlags = UInt32(ACL_ENTRY_INHERITED.rawValue)
        | UInt32(ACL_ENTRY_FILE_INHERIT.rawValue)
        | UInt32(ACL_ENTRY_DIRECTORY_INHERIT.rawValue)
        | UInt32(ACL_ENTRY_LIMIT_INHERIT.rawValue)
        | UInt32(ACL_ENTRY_ONLY_INHERIT.rawValue)
    private static let aclPermissions = UInt64(ACL_READ_DATA.rawValue)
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

    private static func append(_ value: UInt16, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }

    private static func append(_ value: UInt64, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }

    private struct BinaryReader {
        let data: Data
        let end: Int
        var offset: Int

        init(data: Data, range: Range<Int>) {
            self.data = data
            offset = range.lowerBound
            end = range.upperBound
        }

        var isAtEnd: Bool { offset == end }

        mutating func boundedEnd(count: Int) throws -> Int {
            guard count >= 0, offset <= end - count else {
                throw ProjectFileWriteRecoveryRecordError.truncated
            }
            return offset + count
        }

        mutating func readUInt8() throws -> UInt8 {
            guard offset < end else { throw ProjectFileWriteRecoveryRecordError.truncated }
            defer { offset += 1 }
            return data[offset]
        }

        mutating func readUInt16() throws -> UInt16 {
            let bytes = try readData(count: 2)
            return bytes.reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
        }

        mutating func readUInt32() throws -> UInt32 {
            let bytes = try readData(count: 4)
            return bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }

        mutating func readUInt64() throws -> UInt64 {
            let bytes = try readData(count: 8)
            return bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }

        mutating func readData(count: Int) throws -> Data {
            let next = try boundedEnd(count: count)
            defer { offset = next }
            return Data(data[offset..<next])
        }
    }
}

enum ProjectFileWriteRecoveryObjectKind: String, Codable, Equatable, Sendable {
    case regular
    case directory
    case symlink
    case other
}

struct ProjectFileWriteRecoveryIdentityV1: Codable, Equatable, Hashable, Sendable {
    let device: UInt64
    let inode: UInt64
    let generation: UInt64
    let kind: ProjectFileWriteRecoveryObjectKind
    let linkCount: UInt64
    let owner: UInt64
    let group: UInt64
    let permissions: UInt64
    let flags: UInt64
}

/// APFS directory child publication changes `st_nlink`. Continuity therefore
/// authenticates every stable directory field while treating only the bounded,
/// positive directory link count as phase-local. Regular files remain exact.
enum ProjectFileWriteRecoveryIdentityContinuity {
    static func directory(
        _ persisted: ProjectFileWriteRecoveryIdentityV1,
        _ observed: ProjectFileWriteRecoveryIdentityV1
    ) -> Bool {
        guard persisted.kind == .directory, observed.kind == .directory,
              validLinkCount(persisted.linkCount),
              validLinkCount(observed.linkCount) else { return false }
        return persisted.device == observed.device
            && persisted.inode == observed.inode
            && persisted.generation == observed.generation
            && persisted.owner == observed.owner
            && persisted.group == observed.group
            && persisted.permissions == observed.permissions
            && persisted.flags == observed.flags
    }

    static func regular(
        _ persisted: ProjectFileWriteRecoveryIdentityV1,
        _ observed: ProjectFileWriteRecoveryIdentityV1
    ) -> Bool {
        persisted.kind == .regular && observed.kind == .regular
            && persisted.linkCount == 1 && observed.linkCount == 1
            && persisted == observed
    }

    static func validLinkCount(_ value: UInt64) -> Bool {
        value > 0 && value <= UInt64(nlink_t.max)
    }
}

struct ProjectFileWriteRecoveryTransactionV1: Codable, Equatable, Sendable {
    let attemptID: String
    let profileID: String
    let transactionID: String
}

struct ProjectFileWriteRecoverySlotV1: Codable, Equatable, Sendable {
    let recoveryRootIdentity: ProjectFileWriteRecoveryIdentityV1
    let lockIdentity: ProjectFileWriteRecoveryIdentityV1
    let activeIdentity: ProjectFileWriteRecoveryIdentityV1
    let slotGeneration: String
}

struct ProjectFileWriteRecoveryPayloadLinkV1: Codable, Equatable, Sendable {
    let byteCount: UInt64
    let sha256: String
}

struct ProjectFileWriteRecoveryCopyV1: Codable, Equatable, Sendable {
    let identity: ProjectFileWriteRecoveryIdentityV1
    let leaf: String
    let payload: ProjectFileWriteRecoveryPayloadLinkV1
}

struct ProjectFileWriteRecoveryRecordLinkV1: Codable, Equatable, Sendable {
    let identity: ProjectFileWriteRecoveryIdentityV1
    let leaf: String
    let sha256: String
}

struct ProjectFileWriteRecoveryCopiesV1: Codable, Equatable, Sendable {
    let baseline: ProjectFileWriteRecoveryCopyV1
    let proposal: ProjectFileWriteRecoveryCopyV1
    let sourceContract: ProjectFileWriteRecoveryCopyV1
}

struct ProjectFileWriteAnchorProjectV1: Codable, Equatable, Sendable {
    let rootIdentity: ProjectFileWriteRecoveryIdentityV1
}

struct ProjectFileWriteAnchorSourceV1: Codable, Equatable, Sendable {
    let originalIdentity: ProjectFileWriteRecoveryIdentityV1
    let parentIdentity: ProjectFileWriteRecoveryIdentityV1
}

struct ProjectFileWriteAnchorNamespaceV1: Codable, Equatable, Sendable {
    let namespaceVersion: UInt64
    let transactionID: String
}

struct ProjectFileWriteAnchorV1: Codable, Equatable, Sendable {
    let schemaVersion: UInt64
    let recordKind: String
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let project: ProjectFileWriteAnchorProjectV1
    let source: ProjectFileWriteAnchorSourceV1
    let namespace: ProjectFileWriteAnchorNamespaceV1
    let copies: ProjectFileWriteRecoveryCopiesV1
    let projectMutationMayFollowOrHaveOccurred: Bool
}

struct ProjectFileWriteNamespaceReadyLinksV1: Codable, Equatable, Sendable {
    let anchor: ProjectFileWriteRecoveryRecordLinkV1
}

struct ProjectFileWriteRecoveryProjectNamespaceV1: Codable, Equatable, Sendable {
    let namespaceVersion: UInt64
    let transactionID: String
    let transactionDirectoryLeaf: String
    let namespaceReadyLeaf: String
    let stageLeaf: String
}

struct ProjectFileWriteRecoveryProjectV1: Codable, Equatable, Sendable {
    let rootIdentity: ProjectFileWriteRecoveryIdentityV1
    let transactionDirectoryIdentity: ProjectFileWriteRecoveryIdentityV1
}

struct ProjectFileWriteNamespaceReadyV1: Codable, Equatable, Sendable {
    let schemaVersion: UInt64
    let recordKind: String
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let recordLinks: ProjectFileWriteNamespaceReadyLinksV1
    let project: ProjectFileWriteRecoveryProjectV1
    let namespace: ProjectFileWriteRecoveryProjectNamespaceV1
}

/// Bounded bytes plus an inert persisted identity. This is graph evidence, not
/// filesystem authority and cannot open, locate or mutate any object.
struct ProjectFileWriteRecoveryObject: Equatable, Sendable {
    let identity: ProjectFileWriteRecoveryIdentityV1
    let bytes: Data
}

struct ProjectFileWriteRecoveryGraphObjects: Equatable, Sendable {
    let baseline: ProjectFileWriteRecoveryObject
    let proposal: ProjectFileWriteRecoveryObject
    let sourceContract: ProjectFileWriteRecoveryObject
    let anchor: ProjectFileWriteRecoveryObject
    let namespaceReady: ProjectFileWriteRecoveryObject?
    let stageReady: ProjectFileWriteRecoveryObject?
    let verified: ProjectFileWriteRecoveryObject?
}

enum ProjectFileWriteRecoveryRecordKind: String, Equatable, Sendable {
    case anchor
    case namespaceReady
    case stageReady
    case verified
}

enum ProjectFileWriteRecoveryGraphClassification: Equatable, Sendable {
    case anchoredBeforeProjectMutation
    case namespaceReadyPreStage
    case stageReadyPreCommit
    case verifiedNeedsCleanup
}

/// Read-only projections expose only the inert record values required by T3c
/// restart classification. The future record models and their encoders remain
/// private, so these values cannot publish StageReady or Verified records.
struct ProjectFileWriteRecoveryStageInspection: Equatable, Sendable {
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let anchorLink: ProjectFileWriteRecoveryRecordLinkV1
    let namespaceReadyLink: ProjectFileWriteRecoveryRecordLinkV1
    let project: ProjectFileWriteRecoveryProjectV1
    let stageIdentity: ProjectFileWriteRecoveryIdentityV1
    let stagePayload: ProjectFileWriteRecoveryPayloadLinkV1
    let sourceContract: ProjectFileWriteRecoveryPayloadLinkV1
}

struct ProjectFileWriteRecoveryVerifiedEndpointInspection: Equatable, Sendable {
    let identity: ProjectFileWriteRecoveryIdentityV1
    let payload: ProjectFileWriteRecoveryPayloadLinkV1
    let sourceContract: ProjectFileWriteRecoveryPayloadLinkV1
}

struct ProjectFileWriteRecoveryVerifiedInspection: Equatable, Sendable {
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let copies: ProjectFileWriteRecoveryCopiesV1
    let anchorLink: ProjectFileWriteRecoveryRecordLinkV1
    let namespaceReadyLink: ProjectFileWriteRecoveryRecordLinkV1
    let stageReadyLink: ProjectFileWriteRecoveryRecordLinkV1
    let project: ProjectFileWriteRecoveryProjectV1
    let committed: ProjectFileWriteRecoveryVerifiedEndpointInspection
    let displaced: ProjectFileWriteRecoveryVerifiedEndpointInspection
    let sourceParentIdentity: ProjectFileWriteRecoveryIdentityV1
    let stageIdentity: ProjectFileWriteRecoveryIdentityV1
    let stagePayload: ProjectFileWriteRecoveryPayloadLinkV1
    let stageSourceContract: ProjectFileWriteRecoveryPayloadLinkV1
}

private struct ProjectFileWriteStageReadyLinksV1: Codable, Equatable {
    let anchor: ProjectFileWriteRecoveryRecordLinkV1
    let namespaceReady: ProjectFileWriteRecoveryRecordLinkV1
}

private struct ProjectFileWriteStageV1: Codable, Equatable {
    let identity: ProjectFileWriteRecoveryIdentityV1
    let leaf: String
    let payload: ProjectFileWriteRecoveryPayloadLinkV1
    let sourceContract: ProjectFileWriteRecoveryPayloadLinkV1
}

private struct ProjectFileWriteStageReadySyncEvidenceV1: Codable, Equatable {
    let stageFileSynced: Bool
    let transactionDirectorySynced: Bool
    let projectRootSynced: Bool
}

private struct ProjectFileWriteStageReadyV1: Codable, Equatable {
    let schemaVersion: UInt64
    let recordKind: String
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let recordLinks: ProjectFileWriteStageReadyLinksV1
    let project: ProjectFileWriteRecoveryProjectV1
    let stage: ProjectFileWriteStageV1
    let syncEvidence: ProjectFileWriteStageReadySyncEvidenceV1

    fileprivate init(schemaVersion: UInt64, recordKind: String,
                 transaction: ProjectFileWriteRecoveryTransactionV1,
                 slot: ProjectFileWriteRecoverySlotV1,
                 recordLinks: ProjectFileWriteStageReadyLinksV1,
                 project: ProjectFileWriteRecoveryProjectV1,
                 stage: ProjectFileWriteStageV1,
                 syncEvidence: ProjectFileWriteStageReadySyncEvidenceV1) {
        self.schemaVersion = schemaVersion; self.recordKind = recordKind
        self.transaction = transaction; self.slot = slot
        self.recordLinks = recordLinks; self.project = project
        self.stage = stage; self.syncEvidence = syncEvidence
    }
}

private struct ProjectFileWriteVerifiedLinksV1: Codable, Equatable {
    let anchor: ProjectFileWriteRecoveryRecordLinkV1
    let namespaceReady: ProjectFileWriteRecoveryRecordLinkV1
    let stageReady: ProjectFileWriteRecoveryRecordLinkV1
}

private struct ProjectFileWriteVerifiedEndpointV1: Codable, Equatable {
    let identity: ProjectFileWriteRecoveryIdentityV1
    let payload: ProjectFileWriteRecoveryPayloadLinkV1
    let sourceContract: ProjectFileWriteRecoveryPayloadLinkV1
}

private struct ProjectFileWriteVerifiedSourceV1: Codable, Equatable {
    let committed: ProjectFileWriteVerifiedEndpointV1
    let displaced: ProjectFileWriteVerifiedEndpointV1
    let parentIdentity: ProjectFileWriteRecoveryIdentityV1
}

private struct ProjectFileWriteVerifiedSyncEvidenceV1: Codable, Equatable {
    let sourceFileSynced: Bool
    let sourceParentSynced: Bool
    let stageFileSynced: Bool
    let transactionDirectorySynced: Bool
    let projectRootSynced: Bool
}

private struct ProjectFileWriteVerifiedV1: Codable, Equatable {
    let schemaVersion: UInt64
    let recordKind: String
    let cleanupPolicyVersion: UInt64
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let copies: ProjectFileWriteRecoveryCopiesV1
    let recordLinks: ProjectFileWriteVerifiedLinksV1
    let project: ProjectFileWriteRecoveryProjectV1
    let source: ProjectFileWriteVerifiedSourceV1
    let stage: ProjectFileWriteStageV1
    let syncEvidence: ProjectFileWriteVerifiedSyncEvidenceV1

    fileprivate init(schemaVersion: UInt64, recordKind: String,
                 cleanupPolicyVersion: UInt64,
                 transaction: ProjectFileWriteRecoveryTransactionV1,
                 slot: ProjectFileWriteRecoverySlotV1,
                 copies: ProjectFileWriteRecoveryCopiesV1,
                 recordLinks: ProjectFileWriteVerifiedLinksV1,
                 project: ProjectFileWriteRecoveryProjectV1,
                 source: ProjectFileWriteVerifiedSourceV1,
                 stage: ProjectFileWriteStageV1,
                 syncEvidence: ProjectFileWriteVerifiedSyncEvidenceV1) {
        self.schemaVersion = schemaVersion; self.recordKind = recordKind
        self.cleanupPolicyVersion = cleanupPolicyVersion
        self.transaction = transaction; self.slot = slot; self.copies = copies
        self.recordLinks = recordLinks; self.project = project
        self.source = source; self.stage = stage; self.syncEvidence = syncEvidence
    }
}

enum ProjectFileWriteRecoveryRecordCodec {
    static let maximumRecordByteCount = 8_192
    static let anchorLeaf = "anchor.v1.json"
    static let namespaceReadyLeaf = "namespace-ready.v1.json"
    static let stageReadyLeaf = "stage-ready.v1.json"
    static let verifiedLeaf = "verified.v1.json"
    static let preparedStageLeaf = "prepared.stage"
    static let baselineLeaf = "baseline.bytes"
    static let proposalLeaf = "proposal.bytes"
    static let sourceContractLeaf = "source-contract.bin"

    static func transactionDirectoryLeaf(transactionID: String) throws -> String {
        try validateUUID(transactionID)
        return ".fusion-source-save-v1-\(transactionID)"
    }

    static func encode(_ value: ProjectFileWriteAnchorV1) throws -> Data {
        try validate(value)
        return try canonicalEncode(value)
    }

    static func encode(_ value: ProjectFileWriteNamespaceReadyV1) throws -> Data {
        try validate(value)
        return try canonicalEncode(value)
    }

    /// T4's only StageReady publisher. The input is minted by the sealed armed
    /// recovery owner and has no module-visible initializer, so this is not a
    /// generic record-writing surface.
    static func encodeSealedStageReady(
        _ input: ProjectFileWriteStageReadyPublicationInput
    ) throws -> Data {
        let value = ProjectFileWriteStageReadyV1(
            schemaVersion: 1,
            recordKind: "stageReady",
            transaction: input.transaction,
            slot: input.slot,
            recordLinks: ProjectFileWriteStageReadyLinksV1(
                anchor: input.anchorLink,
                namespaceReady: input.namespaceReadyLink),
            project: input.project,
            stage: ProjectFileWriteStageV1(
                identity: input.stageIdentity,
                leaf: preparedStageLeaf,
                payload: input.stagePayload,
                sourceContract: input.sourceContractPayload),
            syncEvidence: ProjectFileWriteStageReadySyncEvidenceV1(
                stageFileSynced: true,
                transactionDirectorySynced: true,
                projectRootSynced: true))
        try validate(value)
        return try canonicalEncode(value)
    }

    /// T5's only Verified publisher. Its input can be minted only after the
    /// sealed prepared owner has completed one admitted descriptor exchange
    /// and authenticated both resulting endpoints.
    static func encodeSealedVerified(
        _ input: ProjectFileWriteVerifiedPublicationInput
    ) throws -> Data {
        let value = ProjectFileWriteVerifiedV1(
            schemaVersion: 1,
            recordKind: "verified",
            cleanupPolicyVersion: 1,
            transaction: input.transaction,
            slot: input.slot,
            copies: input.copies,
            recordLinks: ProjectFileWriteVerifiedLinksV1(
                anchor: input.anchorLink,
                namespaceReady: input.namespaceReadyLink,
                stageReady: input.stageReadyLink),
            project: input.project,
            source: ProjectFileWriteVerifiedSourceV1(
                committed: ProjectFileWriteVerifiedEndpointV1(
                    identity: input.committedIdentity,
                    payload: input.proposalPayload,
                    sourceContract: input.sourceContractPayload),
                displaced: ProjectFileWriteVerifiedEndpointV1(
                    identity: input.displacedIdentity,
                    payload: input.baselinePayload,
                    sourceContract: input.sourceContractPayload),
                parentIdentity: input.sourceParentIdentity),
            stage: ProjectFileWriteStageV1(
                identity: input.displacedIdentity,
                leaf: preparedStageLeaf,
                payload: input.baselinePayload,
                sourceContract: input.sourceContractPayload),
            syncEvidence: ProjectFileWriteVerifiedSyncEvidenceV1(
                sourceFileSynced: true,
                sourceParentSynced: true,
                stageFileSynced: true,
                transactionDirectorySynced: true,
                projectRootSynced: true))
        try validate(value)
        return try canonicalEncode(value)
    }

    static func decodeAnchor(_ data: Data) throws -> ProjectFileWriteAnchorV1 {
        let value: ProjectFileWriteAnchorV1 = try decodeCanonical(data)
        try validate(value)
        return value
    }

    static func decodeNamespaceReady(_ data: Data) throws
        -> ProjectFileWriteNamespaceReadyV1 {
        let value: ProjectFileWriteNamespaceReadyV1 = try decodeCanonical(data)
        try validate(value)
        return value
    }

    /// Strictly validates any supported record while exposing no future-record
    /// value or encoder. T3c can classify fixed files without publishing T4/T5.
    static func classifyRecord(_ data: Data) throws -> ProjectFileWriteRecoveryRecordKind {
        let kind = try declaredKind(data)
        switch kind {
        case .anchor:
            _ = try decodeAnchor(data)
        case .namespaceReady:
            _ = try decodeNamespaceReady(data)
        case .stageReady:
            let value: ProjectFileWriteStageReadyV1 = try decodeCanonical(data)
            try validate(value)
        case .verified:
            let value: ProjectFileWriteVerifiedV1 = try decodeCanonical(data)
            try validate(value)
        }
        return kind
    }

    static func inspectStageReady(_ data: Data) throws
        -> ProjectFileWriteRecoveryStageInspection {
        let value: ProjectFileWriteStageReadyV1 = try decodeCanonical(data)
        try validate(value)
        return ProjectFileWriteRecoveryStageInspection(
            transaction: value.transaction, slot: value.slot,
            anchorLink: value.recordLinks.anchor,
            namespaceReadyLink: value.recordLinks.namespaceReady,
            project: value.project, stageIdentity: value.stage.identity,
            stagePayload: value.stage.payload,
            sourceContract: value.stage.sourceContract)
    }

    static func inspectVerified(_ data: Data) throws
        -> ProjectFileWriteRecoveryVerifiedInspection {
        let value: ProjectFileWriteVerifiedV1 = try decodeCanonical(data)
        try validate(value)
        return ProjectFileWriteRecoveryVerifiedInspection(
            transaction: value.transaction, slot: value.slot, copies: value.copies,
            anchorLink: value.recordLinks.anchor,
            namespaceReadyLink: value.recordLinks.namespaceReady,
            stageReadyLink: value.recordLinks.stageReady,
            project: value.project,
            committed: ProjectFileWriteRecoveryVerifiedEndpointInspection(
                identity: value.source.committed.identity,
                payload: value.source.committed.payload,
                sourceContract: value.source.committed.sourceContract),
            displaced: ProjectFileWriteRecoveryVerifiedEndpointInspection(
                identity: value.source.displaced.identity,
                payload: value.source.displaced.payload,
                sourceContract: value.source.displaced.sourceContract),
            sourceParentIdentity: value.source.parentIdentity,
            stageIdentity: value.stage.identity,
            stagePayload: value.stage.payload,
            stageSourceContract: value.stage.sourceContract)
    }

    static func classifyGraph(_ objects: ProjectFileWriteRecoveryGraphObjects) throws
        -> ProjectFileWriteRecoveryGraphClassification {
        let anchor = try decodeAnchor(objects.anchor.bytes)
        let contract = try ProjectFileWriteSourceContractCodec.decode(objects.sourceContract.bytes)
        try validateGraphRoot(anchor: anchor, contract: contract, objects: objects)

        guard let namespaceObject = objects.namespaceReady else {
            guard objects.stageReady == nil, objects.verified == nil else {
                throw ProjectFileWriteRecoveryRecordError.invalidGraph
            }
            return .anchoredBeforeProjectMutation
        }
        let namespace = try decodeNamespaceReady(namespaceObject.bytes)
        try validate(namespace: namespace, against: anchor,
                     anchorObject: objects.anchor,
                     namespaceObject: namespaceObject)

        guard let stageObject = objects.stageReady else {
            guard objects.verified == nil else {
                throw ProjectFileWriteRecoveryRecordError.invalidGraph
            }
            return .namespaceReadyPreStage
        }
        let stage: ProjectFileWriteStageReadyV1 = try decodeCanonical(stageObject.bytes)
        try validate(stage)
        try validate(stage: stage, against: anchor, namespace: namespace,
                     contract: contract,
                     anchorObject: objects.anchor,
                     namespaceObject: namespaceObject,
                     stageObject: stageObject)

        guard let verifiedObject = objects.verified else {
            return .stageReadyPreCommit
        }
        let verified: ProjectFileWriteVerifiedV1 = try decodeCanonical(verifiedObject.bytes)
        try validate(verified)
        try validate(verified: verified, against: anchor, namespace: namespace,
                     stage: stage, anchorObject: objects.anchor,
                     namespaceObject: namespaceObject,
                     stageObject: stageObject, verifiedObject: verifiedObject)
        return .verifiedNeedsCleanup
    }

    private static func validateGraphRoot(
        anchor: ProjectFileWriteAnchorV1,
        contract: ProjectFileWriteSourceContract,
        objects: ProjectFileWriteRecoveryGraphObjects
    ) throws {
        try requireRecordObject(objects.anchor)
        try requireCopy(anchor.copies.baseline, object: objects.baseline,
                        expectedLeaf: baselineLeaf, maximumBytes: 1_048_576)
        try requireCopy(anchor.copies.proposal, object: objects.proposal,
                        expectedLeaf: proposalLeaf, maximumBytes: 1_048_576)
        try requireCopy(anchor.copies.sourceContract, object: objects.sourceContract,
                        expectedLeaf: sourceContractLeaf,
                        maximumBytes: UInt64(
                            ProjectFileWriteSourceContractCodec.maximumEncodedByteCount))
        guard anchor.source.originalIdentity.permissions == UInt64(contract.metadata.mode),
              anchor.source.originalIdentity.owner == UInt64(contract.metadata.owner),
              anchor.source.originalIdentity.group == UInt64(contract.metadata.group),
              anchor.source.originalIdentity.flags == UInt64(contract.metadata.flags),
              anchor.project.rootIdentity.device == anchor.source.parentIdentity.device,
              anchor.source.parentIdentity.device == anchor.source.originalIdentity.device,
              anchor.slot.recoveryRootIdentity.device == anchor.slot.lockIdentity.device,
              anchor.slot.lockIdentity.device == anchor.slot.activeIdentity.device,
              objects.anchor.identity.device == anchor.slot.activeIdentity.device,
              objects.baseline.identity.device == anchor.slot.activeIdentity.device,
              objects.proposal.identity.device == anchor.slot.activeIdentity.device,
              objects.sourceContract.identity.device == anchor.slot.activeIdentity.device else {
            throw ProjectFileWriteRecoveryRecordError.invalidGraph
        }
    }

    private static func validate(
        namespace: ProjectFileWriteNamespaceReadyV1,
        against anchor: ProjectFileWriteAnchorV1,
        anchorObject: ProjectFileWriteRecoveryObject,
        namespaceObject: ProjectFileWriteRecoveryObject
    ) throws {
        try requireRecordObject(namespaceObject)
        let expectedAnchorLink = try recordLink(anchorObject, leaf: anchorLeaf)
        guard namespace.transaction == anchor.transaction,
              sameSlot(namespace.slot, anchor.slot),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                namespace.project.rootIdentity, anchor.project.rootIdentity),
              namespace.namespace.namespaceVersion == anchor.namespace.namespaceVersion,
              namespace.namespace.transactionID == anchor.namespace.transactionID,
              namespace.recordLinks.anchor == expectedAnchorLink,
              namespaceObject.identity.device == namespace.project.rootIdentity.device,
              namespace.project.transactionDirectoryIdentity.device
                == namespace.project.rootIdentity.device else {
            throw ProjectFileWriteRecoveryRecordError.invalidGraph
        }
    }

    private static func validate(
        stage: ProjectFileWriteStageReadyV1,
        against anchor: ProjectFileWriteAnchorV1,
        namespace: ProjectFileWriteNamespaceReadyV1,
        contract: ProjectFileWriteSourceContract,
        anchorObject: ProjectFileWriteRecoveryObject,
        namespaceObject: ProjectFileWriteRecoveryObject,
        stageObject: ProjectFileWriteRecoveryObject
    ) throws {
        try requireRecordObject(stageObject)
        let expectedAnchorLink = try recordLink(anchorObject, leaf: anchorLeaf)
        let expectedNamespaceLink = try recordLink(
            namespaceObject, leaf: namespaceReadyLeaf)
        guard stage.transaction == anchor.transaction,
              sameSlot(stage.slot, anchor.slot),
              sameProject(stage.project, namespace.project),
              stage.recordLinks.anchor == expectedAnchorLink,
              stage.recordLinks.namespaceReady == expectedNamespaceLink,
              stage.stage.payload == anchor.copies.proposal.payload,
              stage.stage.sourceContract == anchor.copies.sourceContract.payload,
              stage.stage.identity.permissions == UInt64(contract.metadata.mode),
              stage.stage.identity.owner == UInt64(contract.metadata.owner),
              stage.stage.identity.group == UInt64(contract.metadata.group),
              stage.stage.identity.flags == UInt64(contract.metadata.flags),
              stage.stage.identity.device == stage.project.rootIdentity.device,
              stageObject.identity.device == stage.slot.activeIdentity.device else {
            throw ProjectFileWriteRecoveryRecordError.invalidGraph
        }
    }

    private static func validate(
        verified: ProjectFileWriteVerifiedV1,
        against anchor: ProjectFileWriteAnchorV1,
        namespace: ProjectFileWriteNamespaceReadyV1,
        stage: ProjectFileWriteStageReadyV1,
        anchorObject: ProjectFileWriteRecoveryObject,
        namespaceObject: ProjectFileWriteRecoveryObject,
        stageObject: ProjectFileWriteRecoveryObject,
        verifiedObject: ProjectFileWriteRecoveryObject
    ) throws {
        try requireRecordObject(verifiedObject)
        let expectedAnchorLink = try recordLink(anchorObject, leaf: anchorLeaf)
        let expectedNamespaceLink = try recordLink(
            namespaceObject, leaf: namespaceReadyLeaf)
        let expectedStageLink = try recordLink(stageObject, leaf: stageReadyLeaf)
        guard verified.transaction == anchor.transaction,
              sameSlot(verified.slot, anchor.slot),
              verified.copies == anchor.copies,
              sameProject(verified.project, namespace.project),
              verified.recordLinks.anchor == expectedAnchorLink,
              verified.recordLinks.namespaceReady == expectedNamespaceLink,
              verified.recordLinks.stageReady == expectedStageLink,
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                verified.source.parentIdentity, anchor.source.parentIdentity),
              verified.source.committed.identity == stage.stage.identity,
              verified.source.committed.payload == anchor.copies.proposal.payload,
              verified.source.committed.sourceContract == anchor.copies.sourceContract.payload,
              verified.source.displaced.identity == anchor.source.originalIdentity,
              verified.source.displaced.payload == anchor.copies.baseline.payload,
              verified.source.displaced.sourceContract == anchor.copies.sourceContract.payload,
              verified.stage.identity == anchor.source.originalIdentity,
              verified.stage.payload == anchor.copies.baseline.payload,
              verified.stage.sourceContract == anchor.copies.sourceContract.payload,
              verifiedObject.identity.device == verified.slot.activeIdentity.device else {
            throw ProjectFileWriteRecoveryRecordError.invalidGraph
        }
    }

    private static func validate(_ value: ProjectFileWriteAnchorV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "anchor",
              value.projectMutationMayFollowOrHaveOccurred,
              value.namespace.namespaceVersion == 1,
              value.namespace.transactionID == value.transaction.transactionID else {
            throw ProjectFileWriteRecoveryRecordError.unsupportedSchema
        }
        try validate(value.transaction); try validate(value.slot)
        try requireIdentity(value.project.rootIdentity, kind: .directory)
        try requireIdentity(value.source.originalIdentity, kind: .regular, singleLink: true)
        try requireIdentity(value.source.parentIdentity, kind: .directory)
        try requireCopyShape(value.copies.baseline, leaf: baselineLeaf,
                             maximumBytes: 1_048_576)
        try requireCopyShape(value.copies.proposal, leaf: proposalLeaf,
                             maximumBytes: 1_048_576)
        try requireCopyShape(value.copies.sourceContract, leaf: sourceContractLeaf,
                             maximumBytes: UInt64(
                                ProjectFileWriteSourceContractCodec.maximumEncodedByteCount))
        guard value.project.rootIdentity.device == value.source.parentIdentity.device,
              value.source.parentIdentity.device == value.source.originalIdentity.device,
              value.source.originalIdentity.permissions & 0o7000 == 0,
              value.source.originalIdentity.flags == 0,
              value.copies.baseline.identity.device == value.slot.activeIdentity.device,
              value.copies.proposal.identity.device == value.slot.activeIdentity.device,
              value.copies.sourceContract.identity.device == value.slot.activeIdentity.device else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
    }

    private static func validate(_ value: ProjectFileWriteNamespaceReadyV1) throws {
        let expectedTransactionLeaf = try transactionDirectoryLeaf(
            transactionID: value.transaction.transactionID)
        guard value.schemaVersion == 1, value.recordKind == "namespaceReady",
              value.namespace.namespaceVersion == 1,
              value.namespace.transactionID == value.transaction.transactionID,
              value.namespace.transactionDirectoryLeaf == expectedTransactionLeaf,
              value.namespace.namespaceReadyLeaf == namespaceReadyLeaf,
              value.namespace.stageLeaf == preparedStageLeaf else {
            throw ProjectFileWriteRecoveryRecordError.unsupportedSchema
        }
        try validate(value.transaction); try validate(value.slot)
        try requireRecordLink(value.recordLinks.anchor, leaf: anchorLeaf)
        try requireIdentity(value.project.rootIdentity, kind: .directory)
        try requireIdentity(value.project.transactionDirectoryIdentity, kind: .directory,
                            permissions: 0o700, flags: 0)
        guard value.project.rootIdentity.device
                == value.project.transactionDirectoryIdentity.device,
              value.recordLinks.anchor.identity.device == value.slot.activeIdentity.device else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
    }

    private static func validate(_ value: ProjectFileWriteStageReadyV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "stageReady",
              value.stage.leaf == preparedStageLeaf,
              value.syncEvidence.stageFileSynced,
              value.syncEvidence.transactionDirectorySynced,
              value.syncEvidence.projectRootSynced else {
            throw ProjectFileWriteRecoveryRecordError.unsupportedSchema
        }
        try validate(value.transaction); try validate(value.slot)
        try requireRecordLink(value.recordLinks.anchor, leaf: anchorLeaf)
        try requireRecordLink(value.recordLinks.namespaceReady, leaf: namespaceReadyLeaf)
        try requireIdentity(value.project.rootIdentity, kind: .directory)
        try requireIdentity(value.project.transactionDirectoryIdentity, kind: .directory,
                            permissions: 0o700, flags: 0)
        try requireIdentity(value.stage.identity, kind: .regular, singleLink: true)
        try requirePayload(value.stage.payload, maximumBytes: 1_048_576)
        try requirePayload(value.stage.sourceContract,
                           maximumBytes: UInt64(
                            ProjectFileWriteSourceContractCodec.maximumEncodedByteCount))
        guard value.project.rootIdentity.device
                == value.project.transactionDirectoryIdentity.device,
              value.stage.identity.device == value.project.rootIdentity.device,
              value.recordLinks.anchor.identity.device == value.slot.activeIdentity.device,
              value.recordLinks.namespaceReady.identity.device
                == value.project.rootIdentity.device else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
    }

    private static func validate(_ value: ProjectFileWriteVerifiedV1) throws {
        guard value.schemaVersion == 1, value.recordKind == "verified",
              value.cleanupPolicyVersion == 1,
              value.stage.leaf == preparedStageLeaf,
              value.syncEvidence.sourceFileSynced,
              value.syncEvidence.sourceParentSynced,
              value.syncEvidence.stageFileSynced,
              value.syncEvidence.transactionDirectorySynced,
              value.syncEvidence.projectRootSynced else {
            throw ProjectFileWriteRecoveryRecordError.unsupportedSchema
        }
        try validate(value.transaction); try validate(value.slot)
        try requireCopyShape(value.copies.baseline, leaf: baselineLeaf,
                             maximumBytes: 1_048_576)
        try requireCopyShape(value.copies.proposal, leaf: proposalLeaf,
                             maximumBytes: 1_048_576)
        try requireCopyShape(value.copies.sourceContract, leaf: sourceContractLeaf,
                             maximumBytes: UInt64(
                                ProjectFileWriteSourceContractCodec.maximumEncodedByteCount))
        try requireRecordLink(value.recordLinks.anchor, leaf: anchorLeaf)
        try requireRecordLink(value.recordLinks.namespaceReady, leaf: namespaceReadyLeaf)
        try requireRecordLink(value.recordLinks.stageReady, leaf: stageReadyLeaf)
        try requireIdentity(value.project.rootIdentity, kind: .directory)
        try requireIdentity(value.project.transactionDirectoryIdentity, kind: .directory,
                            permissions: 0o700, flags: 0)
        try requireIdentity(value.source.parentIdentity, kind: .directory)
        for endpoint in [value.source.committed, value.source.displaced] {
            try requireIdentity(endpoint.identity, kind: .regular, singleLink: true)
            try requirePayload(endpoint.payload, maximumBytes: 1_048_576)
            try requirePayload(endpoint.sourceContract,
                               maximumBytes: UInt64(
                                ProjectFileWriteSourceContractCodec.maximumEncodedByteCount))
        }
        try requireIdentity(value.stage.identity, kind: .regular, singleLink: true)
        try requirePayload(value.stage.payload, maximumBytes: 1_048_576)
        try requirePayload(value.stage.sourceContract,
                           maximumBytes: UInt64(
                            ProjectFileWriteSourceContractCodec.maximumEncodedByteCount))
        guard value.project.rootIdentity.device
                == value.project.transactionDirectoryIdentity.device,
              value.source.parentIdentity.device == value.project.rootIdentity.device,
              value.source.committed.identity.device == value.project.rootIdentity.device,
              value.source.displaced.identity.device == value.project.rootIdentity.device,
              value.stage.identity.device == value.project.rootIdentity.device,
              value.copies.baseline.identity.device == value.slot.activeIdentity.device,
              value.copies.proposal.identity.device == value.slot.activeIdentity.device,
              value.copies.sourceContract.identity.device == value.slot.activeIdentity.device,
              value.recordLinks.anchor.identity.device == value.slot.activeIdentity.device,
              value.recordLinks.stageReady.identity.device == value.slot.activeIdentity.device,
              value.recordLinks.namespaceReady.identity.device
                == value.project.rootIdentity.device,
              value.source.committed.payload == value.copies.proposal.payload,
              value.source.committed.sourceContract == value.copies.sourceContract.payload,
              value.source.displaced.payload == value.copies.baseline.payload,
              value.source.displaced.sourceContract == value.copies.sourceContract.payload,
              value.stage.identity == value.source.displaced.identity,
              value.stage.payload == value.copies.baseline.payload,
              value.stage.sourceContract == value.copies.sourceContract.payload else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
    }

    private static func validate(_ transaction: ProjectFileWriteRecoveryTransactionV1) throws {
        try validateUUID(transaction.attemptID)
        try validateUUID(transaction.profileID)
        try validateUUID(transaction.transactionID)
    }

    private static func sameSlot(
        _ left: ProjectFileWriteRecoverySlotV1,
        _ right: ProjectFileWriteRecoverySlotV1
    ) -> Bool {
        left.slotGeneration == right.slotGeneration
            && ProjectFileWriteRecoveryIdentityContinuity.directory(
                left.recoveryRootIdentity, right.recoveryRootIdentity)
            && ProjectFileWriteRecoveryIdentityContinuity.regular(
                left.lockIdentity, right.lockIdentity)
            && ProjectFileWriteRecoveryIdentityContinuity.directory(
                left.activeIdentity, right.activeIdentity)
    }

    private static func sameProject(
        _ left: ProjectFileWriteRecoveryProjectV1,
        _ right: ProjectFileWriteRecoveryProjectV1
    ) -> Bool {
        ProjectFileWriteRecoveryIdentityContinuity.directory(
            left.rootIdentity, right.rootIdentity)
            && ProjectFileWriteRecoveryIdentityContinuity.directory(
                left.transactionDirectoryIdentity,
                right.transactionDirectoryIdentity)
    }

    private static func validate(_ slot: ProjectFileWriteRecoverySlotV1) throws {
        try validateUUID(slot.slotGeneration)
        try requireIdentity(slot.recoveryRootIdentity, kind: .directory,
                            permissions: 0o700, flags: 0)
        try requireIdentity(slot.lockIdentity, kind: .regular,
                            singleLink: true, permissions: 0o600, flags: 0)
        try requireIdentity(slot.activeIdentity, kind: .directory,
                            permissions: 0o700, flags: 0)
        guard slot.recoveryRootIdentity.device == slot.lockIdentity.device,
              slot.lockIdentity.device == slot.activeIdentity.device,
              slot.recoveryRootIdentity.owner == slot.lockIdentity.owner,
              slot.lockIdentity.owner == slot.activeIdentity.owner,
              slot.recoveryRootIdentity.group == slot.lockIdentity.group,
              slot.lockIdentity.group == slot.activeIdentity.group else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
    }

    private static func requireIdentity(
        _ value: ProjectFileWriteRecoveryIdentityV1,
        kind: ProjectFileWriteRecoveryObjectKind,
        singleLink: Bool = false,
        permissions: UInt64? = nil,
        flags: UInt64? = nil
    ) throws {
        guard value.device > 0, value.inode > 0, value.kind == kind,
              ProjectFileWriteRecoveryIdentityContinuity.validLinkCount(
                value.linkCount),
              value.owner <= UInt64(UInt32.max),
              value.group <= UInt64(UInt32.max),
              value.permissions <= 0o7777,
              value.flags <= UInt64(UInt32.max),
              !singleLink || value.linkCount == 1,
              permissions == nil || value.permissions == permissions,
              flags == nil || value.flags == flags else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
    }

    private static func requireCopyShape(_ value: ProjectFileWriteRecoveryCopyV1,
                                         leaf: String,
                                         maximumBytes: UInt64) throws {
        guard value.leaf == leaf else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
        try requireIdentity(value.identity, kind: .regular, singleLink: true,
                            permissions: 0o600, flags: 0)
        try requirePayload(value.payload, maximumBytes: maximumBytes)
    }

    private static func requireRecordLink(_ value: ProjectFileWriteRecoveryRecordLinkV1,
                                          leaf: String) throws {
        guard value.leaf == leaf else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
        try requireIdentity(value.identity, kind: .regular, singleLink: true,
                            permissions: 0o600, flags: 0)
        try validateSHA(value.sha256)
    }

    private static func requirePayload(_ value: ProjectFileWriteRecoveryPayloadLinkV1,
                                       maximumBytes: UInt64) throws {
        guard value.byteCount <= maximumBytes else {
            throw ProjectFileWriteRecoveryRecordError.oversized
        }
        try validateSHA(value.sha256)
    }

    private static func requireCopy(_ copy: ProjectFileWriteRecoveryCopyV1,
                                    object: ProjectFileWriteRecoveryObject,
                                    expectedLeaf: String,
                                    maximumBytes: UInt64) throws {
        try requireCopyShape(copy, leaf: expectedLeaf, maximumBytes: maximumBytes)
        guard UInt64(object.bytes.count) <= maximumBytes,
              copy.identity == object.identity,
              copy.payload.byteCount == UInt64(object.bytes.count),
              copy.payload.sha256 == sha256(object.bytes) else {
            throw ProjectFileWriteRecoveryRecordError.invalidGraph
        }
    }

    private static func requireRecordObject(_ object: ProjectFileWriteRecoveryObject) throws {
        guard object.bytes.count <= maximumRecordByteCount else {
            throw ProjectFileWriteRecoveryRecordError.oversized
        }
        try requireIdentity(object.identity, kind: .regular, singleLink: true,
                            permissions: 0o600, flags: 0)
    }

    private static func recordLink(_ object: ProjectFileWriteRecoveryObject,
                                   leaf: String) throws -> ProjectFileWriteRecoveryRecordLinkV1 {
        try requireRecordObject(object)
        return ProjectFileWriteRecoveryRecordLinkV1(
            identity: object.identity, leaf: leaf, sha256: sha256(object.bytes))
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func validateUUID(_ value: String) throws {
        guard let parsed = UUID(uuidString: value),
              parsed.uuidString.lowercased() == value else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
    }

    private static func validateSHA(_ value: String) throws {
        guard value.utf8.count == 64,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw ProjectFileWriteRecoveryRecordError.invalidSemantic
        }
    }

    private static func declaredKind(_ data: Data) throws
        -> ProjectFileWriteRecoveryRecordKind {
        try validateJSONStructure(data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["recordKind"] as? String,
              let kind = ProjectFileWriteRecoveryRecordKind(rawValue: raw) else {
            throw ProjectFileWriteRecoveryRecordError.invalidWire
        }
        return kind
    }

    private static func canonicalEncode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do { data = try encoder.encode(value) }
        catch { throw ProjectFileWriteRecoveryRecordError.invalidWire }
        guard data.count <= maximumRecordByteCount else {
            throw ProjectFileWriteRecoveryRecordError.oversized
        }
        return data
    }

    private static func decodeCanonical<T: Codable & Equatable>(_ data: Data) throws -> T {
        try validateJSONStructure(data)
        let decoded: T
        do { decoded = try JSONDecoder().decode(T.self, from: data) }
        catch { throw ProjectFileWriteRecoveryRecordError.invalidWire }
        guard try canonicalEncode(decoded) == data else {
            throw ProjectFileWriteRecoveryRecordError.noncanonical
        }
        return decoded
    }

    private static func validateJSONStructure(_ data: Data) throws {
        guard !data.isEmpty else { throw ProjectFileWriteRecoveryRecordError.invalidWire }
        guard data.count <= maximumRecordByteCount else {
            throw ProjectFileWriteRecoveryRecordError.oversized
        }
        var scanner = CanonicalJSONScanner(data)
        try scanner.validate()
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data) }
        catch { throw ProjectFileWriteRecoveryRecordError.invalidWire }
        try validateKeySets(object)
    }

    /// Shares the bounded lexical scanner with the separate finalization
    /// envelope. Its codec still validates its own schema and canonical bytes.
    static func validateFinalizationJSONStructure(_ data: Data) throws {
        guard !data.isEmpty, data.count <= 16_384 else {
            throw ProjectFileWriteRecoveryRecordError.oversized
        }
        var scanner = CanonicalJSONScanner(data)
        try scanner.validate()
    }

    private static let allowedKeySets: Set<Set<String>> = [
        ["device", "inode", "generation", "kind", "linkCount", "owner", "group", "permissions", "flags"],
        ["attemptID", "profileID", "transactionID"],
        ["recoveryRootIdentity", "lockIdentity", "activeIdentity", "slotGeneration"],
        ["byteCount", "sha256"],
        ["identity", "leaf", "payload"],
        ["identity", "leaf", "sha256"],
        ["baseline", "proposal", "sourceContract"],
        ["rootIdentity"],
        ["originalIdentity", "parentIdentity"],
        ["namespaceVersion", "transactionID"],
        ["schemaVersion", "recordKind", "transaction", "slot", "project", "source", "namespace", "copies", "projectMutationMayFollowOrHaveOccurred"],
        ["anchor"],
        ["rootIdentity", "transactionDirectoryIdentity"],
        ["namespaceVersion", "transactionID", "transactionDirectoryLeaf", "namespaceReadyLeaf", "stageLeaf"],
        ["schemaVersion", "recordKind", "transaction", "slot", "recordLinks", "project", "namespace"],
        ["anchor", "namespaceReady"],
        ["identity", "leaf", "payload", "sourceContract"],
        ["stageFileSynced", "transactionDirectorySynced", "projectRootSynced"],
        ["schemaVersion", "recordKind", "transaction", "slot", "recordLinks", "project", "stage", "syncEvidence"],
        ["anchor", "namespaceReady", "stageReady"],
        ["identity", "payload", "sourceContract"],
        ["committed", "displaced", "parentIdentity"],
        ["sourceFileSynced", "sourceParentSynced", "stageFileSynced", "transactionDirectorySynced", "projectRootSynced"],
        ["schemaVersion", "recordKind", "cleanupPolicyVersion", "transaction", "slot", "copies", "recordLinks", "project", "source", "stage", "syncEvidence"],
    ]

    private static func validateKeySets(_ value: Any) throws {
        if let object = value as? [String: Any] {
            guard object.count <= 12, allowedKeySets.contains(Set(object.keys)) else {
                throw ProjectFileWriteRecoveryRecordError.invalidWire
            }
            for nested in object.values { try validateKeySets(nested) }
        } else if let array = value as? [Any] {
            guard array.count <= 128 else {
                throw ProjectFileWriteRecoveryRecordError.invalidWire
            }
            for nested in array { try validateKeySets(nested) }
        }
    }

    private struct CanonicalJSONScanner {
        private let bytes: [UInt8]
        private var index = 0
        private let maximumDepth = 12

        init(_ data: Data) { bytes = Array(data) }

        mutating func validate() throws {
            try value(depth: 0)
            guard index == bytes.count else {
                throw ProjectFileWriteRecoveryRecordError.noncanonical
            }
        }

        private mutating func value(depth: Int) throws {
            guard index < bytes.count else {
                throw ProjectFileWriteRecoveryRecordError.truncated
            }
            switch bytes[index] {
            case 123:
                guard depth < maximumDepth else {
                    throw ProjectFileWriteRecoveryRecordError.invalidWire
                }
                try object(depth: depth + 1)
            case 91:
                guard depth < maximumDepth else {
                    throw ProjectFileWriteRecoveryRecordError.invalidWire
                }
                try array(depth: depth + 1)
            case 34: _ = try string()
            case 116: try literal("true")
            case 102: try literal("false")
            case 110: try literal("null")
            case 48...57: try unsignedInteger()
            default: throw ProjectFileWriteRecoveryRecordError.invalidWire
            }
        }

        private mutating func object(depth: Int) throws {
            index += 1
            if consume(125) { return }
            var keys = Set<String>()
            while true {
                let token = try string()
                let tokenData = Data(bytes[token])
                guard let key = try? JSONDecoder().decode(String.self, from: tokenData),
                      keys.count < 12, keys.insert(key).inserted,
                      consume(58) else {
                    throw ProjectFileWriteRecoveryRecordError.invalidWire
                }
                try value(depth: depth)
                if consume(125) { return }
                guard consume(44) else {
                    throw ProjectFileWriteRecoveryRecordError.invalidWire
                }
            }
        }

        private mutating func array(depth: Int) throws {
            index += 1
            if consume(93) { return }
            var count = 0
            while true {
                guard count < 128 else {
                    throw ProjectFileWriteRecoveryRecordError.invalidWire
                }
                try value(depth: depth); count += 1
                if consume(93) { return }
                guard consume(44) else {
                    throw ProjectFileWriteRecoveryRecordError.invalidWire
                }
            }
        }

        private mutating func string() throws -> Range<Int> {
            let start = index
            guard consume(34) else {
                throw ProjectFileWriteRecoveryRecordError.invalidWire
            }
            while index < bytes.count {
                let byte = bytes[index]; index += 1
                if byte == 34 { return start..<index }
                guard byte >= 32 else {
                    throw ProjectFileWriteRecoveryRecordError.invalidWire
                }
                if byte == 92 {
                    guard index < bytes.count else {
                        throw ProjectFileWriteRecoveryRecordError.truncated
                    }
                    let escaped = bytes[index]; index += 1
                    if escaped == 117 {
                        guard index + 4 <= bytes.count,
                              bytes[index..<(index + 4)].allSatisfy({
                                (48...57).contains($0) || (65...70).contains($0)
                                    || (97...102).contains($0)
                              }) else {
                            throw ProjectFileWriteRecoveryRecordError.invalidWire
                        }
                        index += 4
                    } else if ![34, 47, 92, 98, 102, 110, 114, 116].contains(escaped) {
                        throw ProjectFileWriteRecoveryRecordError.invalidWire
                    }
                }
            }
            throw ProjectFileWriteRecoveryRecordError.truncated
        }

        private mutating func unsignedInteger() throws {
            guard index < bytes.count else {
                throw ProjectFileWriteRecoveryRecordError.truncated
            }
            if bytes[index] == 48 {
                index += 1
                guard index == bytes.count || !(48...57).contains(bytes[index]) else {
                    throw ProjectFileWriteRecoveryRecordError.noncanonical
                }
                return
            }
            let start = index
            while index < bytes.count, (48...57).contains(bytes[index]) { index += 1 }
            guard index > start else {
                throw ProjectFileWriteRecoveryRecordError.invalidWire
            }
        }

        private mutating func literal(_ literal: String) throws {
            let expected = Array(literal.utf8)
            guard index <= bytes.count - expected.count,
                  Array(bytes[index..<(index + expected.count)]) == expected else {
                throw ProjectFileWriteRecoveryRecordError.invalidWire
            }
            index += expected.count
        }

        private mutating func consume(_ byte: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }
    }
}
