import Darwin
import Foundation
import FusionCore

/// The sole injected stage-byte primitive. All other stage operations are
/// descriptor-relative fixed syscalls owned by the sealed project grant. This
/// seam exists so short-write, EINTR and ENOSPC behavior is deterministic.
protocol ProjectFileWriteStageByteWriting: Sendable {
    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int
}

struct ProjectFileWritePOSIXStageByteWriter: ProjectFileWriteStageByteWriting {
    func write(_ descriptor: Int32, bytes: UnsafeRawBufferPointer) throws -> Int {
        let value = Darwin.write(descriptor, bytes.baseAddress, bytes.count)
        guard value >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return value
    }
}

struct ProjectFileWriteStageMaterialization: Sendable {
    let identity: ProjectFileWriteRecoveryIdentityV1
    let payload: ProjectFileWriteRecoveryPayloadLinkV1
}

/// T4 prepares and proves a same-volume stage only. It has no source mutation,
/// exchange, cleanup or commit-admission primitive.
struct ProjectFileWriteStageWorker: Sendable {
    private let byteWriter: any ProjectFileWriteStageByteWriting

    init(
        byteWriter: any ProjectFileWriteStageByteWriting =
            ProjectFileWritePOSIXStageByteWriter()
    ) {
        self.byteWriter = byteWriter
    }

    func materialize(
        descriptor: Int32,
        proposal: Data,
        contract: ProjectFileWriteSourceContract,
        grant: ProjectFileWriteRecoveryProjectGrant,
        checkpoint: @Sendable (ProjectFileWriteRecoveryStageBoundary) throws -> Void
    ) throws -> ProjectFileWriteStageMaterialization {
        guard proposal.count <= EditorTextLimits.maximumFileBytes else {
            throw ProjectFileWriteRecoveryStoreError.unsupported
        }
        let initial = try ProjectFileWriteRecoveryStore.identity(descriptor)
        guard initial.kind == .regular, initial.linkCount == 1,
              initial.owner == UInt64(geteuid()), initial.permissions == 0o600,
              initial.flags == 0 else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }

        try checkpoint(.writeStage)
        try writeAll(proposal, descriptor: descriptor, grant: grant)
        try reproduceMetadata(
            contract.metadata, descriptor: descriptor, grant: grant,
            checkpoint: checkpoint)

        try checkpoint(.verifyStageReadback)
        let observed = try verifyExisting(
            descriptor: descriptor, bytes: proposal,
            contract: contract)
        return ProjectFileWriteStageMaterialization(
            identity: observed,
            payload: ProjectFileWriteRecoveryPayloadLinkV1(
                byteCount: UInt64(proposal.count),
                sha256: ProjectFileWriteRecoveryStore.sha256(proposal)))
    }

    private func writeAll(
        _ data: Data,
        descriptor: Int32,
        grant: ProjectFileWriteRecoveryProjectGrant
    ) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                do {
                    let count = try grant.performStageWrite {
                        try byteWriter.write(
                            descriptor,
                            bytes: UnsafeRawBufferPointer(
                                start: raw.baseAddress!.advanced(by: offset),
                                count: raw.count - offset))
                    }
                    guard count > 0, count <= raw.count - offset else {
                        throw ProjectFileWriteRecoveryStoreError.system
                    }
                    offset += count
                } catch let error as POSIXError where error.code == .EINTR {
                    continue
                } catch let error as POSIXError where error.code == .ENOSPC {
                    throw ProjectFileWriteRecoveryStoreError.system
                } catch is POSIXError {
                    throw ProjectFileWriteRecoveryStoreError.system
                }
            }
        }
    }

    private func reproduceMetadata(
        _ metadata: ProjectFileWriteSourceContractMetadata,
        descriptor: Int32,
        grant: ProjectFileWriteRecoveryProjectGrant,
        checkpoint: @Sendable (ProjectFileWriteRecoveryStageBoundary) throws -> Void
    ) throws {
        try checkpoint(.reproduceStageOwnership)
        guard try grant.performStageMutation({
            Darwin.fchown(descriptor, uid_t.max, gid_t(metadata.group))
        }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }

        try checkpoint(.reproduceStageACL)
        try reproduceACL(metadata.acl, descriptor: descriptor, grant: grant)

        try checkpoint(.reproduceStageXattr)
        let expectedNames = Set(metadata.reproducibleXattrs.map(\.name))
        for name in try currentXattrNames(descriptor) where !expectedNames.contains(name) {
            let result = try withName(name) { pointer in
                try grant.performStageMutation {
                    Darwin.fremovexattr(descriptor, pointer, 0)
                }
            }
            guard result == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
        }
        for xattr in metadata.reproducibleXattrs {
            let result = try xattr.name.withUnsafeBytes { nameRaw -> Int32 in
                let name = nameRaw.bindMemory(to: UInt8.self)
                guard !name.isEmpty, !name.contains(0) else {
                    throw ProjectFileWriteRecoveryStoreError.unsupported
                }
                var terminated = Array(name)
                terminated.append(0)
                return try terminated.withUnsafeBufferPointer { nameBuffer in
                    try xattr.value.withUnsafeBytes { valueRaw in
                        try grant.performStageMutation {
                            Darwin.fsetxattr(
                                descriptor,
                                UnsafePointer<CChar>(OpaquePointer(nameBuffer.baseAddress!)),
                                valueRaw.baseAddress,
                                valueRaw.count,
                                0,
                                0)
                        }
                    }
                }
            }
            guard result == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
        }

        try checkpoint(.reproduceStageMode)
        guard try grant.performStageMutation({
            Darwin.fchmod(descriptor, mode_t(metadata.mode))
        }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }

        try checkpoint(.reproduceStageFlags)
        guard try grant.performStageMutation({
            Darwin.fchflags(descriptor, UInt32(metadata.flags))
        }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
    }

    private func currentXattrNames(_ descriptor: Int32) throws -> [Data] {
        let count = Darwin.flistxattr(descriptor, nil, 0, 0)
        guard count >= 0,
              count <= ProjectFileWriteSourceObserver.Limits.xattrListBytes else {
            throw ProjectFileWriteRecoveryStoreError.unsupported
        }
        guard count > 0 else { return [] }
        var bytes = Data(count: count)
        let read = bytes.withUnsafeMutableBytes {
            Darwin.flistxattr(descriptor, $0.baseAddress, count, 0)
        }
        guard read == count, bytes.last == 0 else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        var result = [Data]()
        var start = bytes.startIndex
        for index in bytes.indices where bytes[index] == 0 {
            let name = Data(bytes[start..<index])
            guard !name.isEmpty else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            if name != NativeAgentFileMetadata.systemProvenanceAttribute {
                result.append(name)
            }
            start = bytes.index(after: index)
        }
        guard start == bytes.endIndex else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        return result
    }

    private func withName<T>(
        _ name: Data,
        _ body: (UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        guard !name.isEmpty, !name.contains(0) else {
            throw ProjectFileWriteRecoveryStoreError.unsupported
        }
        let terminated = name.map { CChar(bitPattern: $0) } + [0]
        return try terminated.withUnsafeBufferPointer {
            try body($0.baseAddress!)
        }
    }

    private func reproduceACL(
        _ observation: ProjectFileWriteSourceContractACL,
        descriptor: Int32,
        grant: ProjectFileWriteRecoveryProjectGrant
    ) throws {
        switch observation {
        case .absent:
            errno = 0
            if let existing = Darwin.acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) {
                Darwin.acl_free(UnsafeMutableRawPointer(existing))
                guard let empty = Darwin.acl_init(0) else {
                    throw ProjectFileWriteRecoveryStore.failure()
                }
                defer { Darwin.acl_free(UnsafeMutableRawPointer(empty)) }
                guard try grant.performStageMutation({
                    Darwin.acl_set_fd_np(descriptor, empty, ACL_TYPE_EXTENDED)
                }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
            } else if errno != ENOENT {
                throw ProjectFileWriteRecoveryStore.failure()
            }
        case .present(let entries, let globalFlags):
            guard entries.count <= Int(Int32.max),
                  let initial = Darwin.acl_init(Int32(entries.count)) else {
                throw ProjectFileWriteRecoveryStoreError.system
            }
            var acl: acl_t? = initial
            defer {
                if let acl { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }
            }
            for value in entries {
                var entry: acl_entry_t?
                guard Darwin.acl_create_entry(&acl, &entry) == 0,
                      let entry,
                      Darwin.acl_set_tag_type(entry, acl_tag_t(value.tag)) == 0,
                      value.qualifier.count == MemoryLayout<uuid_t>.size,
                      value.qualifier.withUnsafeBytes({
                          Darwin.acl_set_qualifier(entry, $0.baseAddress)
                      }) == 0,
                      Darwin.acl_set_permset_mask_np(
                          entry, acl_permset_mask_t(value.permissions)) == 0 else {
                    throw ProjectFileWriteRecoveryStoreError.unsupported
                }
                try setFlags(
                    UnsafeMutableRawPointer(entry), value: value.flags,
                    candidates: Self.entryFlags)
            }
            guard let acl else { throw ProjectFileWriteRecoveryStoreError.system }
            try setFlags(
                UnsafeMutableRawPointer(acl), value: globalFlags,
                candidates: Self.globalFlags)
            guard Darwin.acl_valid(acl) == 0 else {
                throw ProjectFileWriteRecoveryStoreError.unsupported
            }
            guard try grant.performStageMutation({
                Darwin.acl_set_fd_np(descriptor, acl, ACL_TYPE_EXTENDED)
            }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
        }
    }

    func verifyExisting(
        descriptor: Int32,
        bytes: Data,
        contract: ProjectFileWriteSourceContract
    ) throws -> ProjectFileWriteRecoveryIdentityV1 {
        let fileSystem = ProjectFileWriteObservationPOSIXFileSystem()
        let status: ProjectFileWriteObservationStatus
        do { status = try fileSystem.status(descriptor) }
        catch { throw ProjectFileWriteRecoveryStoreError.system }
        let observation: ProjectFileWriteSourceObservation
        do {
            observation = try bytes.withUnsafeBytes {
                try ProjectFileWriteSourceObserver(fileSystem: fileSystem).observe(
                    descriptor: descriptor,
                    expectedIdentity: status.identity,
                    baseline: $0)
            }
        } catch {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let expectedACL: ProjectFileWriteSourceContractACL
        switch observation.metadata.acl {
        case .absent:
            expectedACL = .absent
        case .present(_, let entries, let globalFlags):
            expectedACL = .present(entries: entries, globalFlags: globalFlags)
        }
        let expectedXattrs = observation.metadata.xattrs.map {
            ProjectFileWriteSourceContractXattr(name: $0.key, value: $0.value)
        }.sorted { $0.name.lexicographicallyPrecedes($1.name) }
        guard observation.byteCount == bytes.count,
              observation.metadata.mode == contract.metadata.mode,
              observation.metadata.owner == contract.metadata.owner,
              observation.metadata.group == contract.metadata.group,
              observation.metadata.flags == contract.metadata.flags,
              expectedACL == contract.metadata.acl,
              expectedXattrs == contract.metadata.reproducibleXattrs,
              try ProjectFileWriteRecoveryStore.readExact(
                descriptor, maximum: EditorTextLimits.maximumFileBytes) == bytes else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        return try ProjectFileWriteRecoveryStore.identity(descriptor)
    }

    private func setFlags(
        _ object: UnsafeMutableRawPointer,
        value: UInt32,
        candidates: [acl_flag_t]
    ) throws {
        let allowed = candidates.reduce(UInt32(0)) {
            $0 | UInt32($1.rawValue)
        }
        guard value & ~allowed == 0 else {
            throw ProjectFileWriteRecoveryStoreError.unsupported
        }
        var set: acl_flagset_t?
        guard Darwin.acl_get_flagset_np(object, &set) == 0, let set,
              Darwin.acl_clear_flags_np(set) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
        for candidate in candidates
            where value & UInt32(candidate.rawValue) != 0 {
            guard Darwin.acl_add_flag_np(set, candidate) == 0 else {
                throw ProjectFileWriteRecoveryStore.failure()
            }
        }
        guard Darwin.acl_set_flagset_np(object, set) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
    }

    private static let globalFlags: [acl_flag_t] = [
        ACL_FLAG_DEFER_INHERIT, ACL_FLAG_NO_INHERIT,
    ]
    private static let entryFlags: [acl_flag_t] = [
        ACL_ENTRY_INHERITED, ACL_ENTRY_FILE_INHERIT,
        ACL_ENTRY_DIRECTORY_INHERIT, ACL_ENTRY_LIMIT_INHERIT,
        ACL_ENTRY_ONLY_INHERIT,
    ]
}
