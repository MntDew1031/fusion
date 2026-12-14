import Darwin
import Foundation

/// Path operations retain their own journal before touching public names. They
/// never reuse the text replacement worker or manufacture empty-file proposals.
extension AgentWorkspaceRoot {
    func commitPathMutation(_ pending: NativeAgentPreparedMutation,
                            authorization: NativeWorkspacePublicationFence,
                            checkpoint: @Sendable (NativeAgentMutationBoundary) throws -> Void) -> NativeWorkspaceToolResult {
        var committed = false
        var recoveryPath: String?
        do {
            try Task.checkCancellation()
            try validate()
            guard authorization.authorize(grantID: pending.review.grantID) else { throw CancellationError() }
            let recoverySession = try beginRecovery(authorization: authorization, grantID: pending.review.grantID)
            defer { withExtendedLifetime(recoverySession) {} }
            let recovery = recoverySession.root
            try verify(path: pending.parentPath, directory: true, chain: pending.parentChain)
            let (sourceParent, _) = try open(path: pending.parentPath, directory: true)
            try validateMutationDestination(pending, parent: sourceParent)

            let targetParent: AgentWorkspaceDescriptor
            if let destination = pending.destination {
                try verify(path: destination.parentPath, directory: true, chain: destination.parentChain)
                (targetParent, _) = try open(path: destination.parentPath, directory: true)
                try requireAbsent(targetParent.value, destination.leaf)
            } else { targetParent = sourceParent }

            try recoverySession.revalidate()
            let leaf = ".fusion-agent-recovery-" + pending.review.id.uuidString.lowercased()
            guard Darwin.mkdirat(recovery.descriptor.value, leaf, 0o700) == 0 else { throw NativeAgentMutationFailure.unavailable }
            recoveryPath = leaf
            let journal = try AgentWorkspaceDescriptor(Darwin.openat(recovery.descriptor.value, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
            let journalIdentity = try journal.metadata()

            let endpoint: AgentWorkspaceDescriptor
            let endpointIdentity: AgentWorkspaceMetadata
            let endpointProvenance: Data?
            switch pending.review.operation {
            case .createDirectory:
                // Match the first file writer's private-by-default permissions.
                guard Darwin.mkdirat(journal.value, "directory", 0o700) == 0 else { throw NativeAgentMutationFailure.unavailable }
                endpoint = try AgentWorkspaceDescriptor(Darwin.openat(journal.value, "directory", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
                endpointIdentity = try endpoint.metadata()
                endpointProvenance = try requirePlainMetadata(endpoint)
                try authenticateEmptyMutationDirectory(parent: journal.value, leaf: "directory", expected: endpointIdentity, provenance: endpointProvenance)
            case .moveFile:
                guard let original = pending.review.oldText, let expected = pending.originalIdentity,
                      pending.destination != nil else { throw NativeAgentMutationFailure.unsupportedMove }
                _ = try createMutationFile(parent: journal.value, name: "original", bytes: Data(original.utf8))
                (endpoint, _) = try open(path: pending.review.path, directory: false)
                endpointIdentity = expected
                endpointProvenance = pending.provenance
            default: throw NativeAgentMutationFailure.unavailable
            }

            let intent = NativeAgentPathMutationIntent(pending: pending, endpoint: endpointIdentity,
                root: identity, journal: journalIdentity, sourceHash: pending.review.oldText.map { mutationHash(Data($0.utf8)) })
            let intentBytes = try JSONEncoder().encode(intent)
            _ = try createMutationFile(parent: journal.value, name: "intent.json", bytes: intentBytes)
            guard Darwin.fsync(endpoint.value) == 0, Darwin.fsync(journal.value) == 0,
                  Darwin.fsync(sourceParent.value) == 0, Darwin.fsync(targetParent.value) == 0,
                  Darwin.fsync(recovery.descriptor.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
            try checkpoint(.recoveryReady)
            try Task.checkCancellation()
            try validatePathMutation(pending, sourceParent: sourceParent, targetParent: targetParent,
                recovery: recovery, journal: journal, journalLeaf: leaf, journalIdentity: journalIdentity,
                endpointIdentity: endpointIdentity, endpointProvenance: endpointProvenance)
            try checkpoint(.beforeCommit)
            try Task.checkCancellation()
            try validatePathMutation(pending, sourceParent: sourceParent, targetParent: targetParent,
                recovery: recovery, journal: journal, journalLeaf: leaf, journalIdentity: journalIdentity,
                endpointIdentity: endpointIdentity, endpointProvenance: endpointProvenance)

            try recoverySession.revalidate()
            let archive = try recovery.recoveryArchive(create: true)
            let archiveIdentity = try recovery.authenticateRecoveryArchive(archive)
            try validatePathMutation(pending, sourceParent: sourceParent, targetParent: targetParent,
                recovery: recovery, journal: journal, journalLeaf: leaf, journalIdentity: journalIdentity,
                endpointIdentity: endpointIdentity, endpointProvenance: endpointProvenance)
            let renameParent = pending.review.operation == .createDirectory ? journal : sourceParent
            let renameLeaf = pending.review.operation == .createDirectory ? "directory" : pending.leaf
            let targetLeaf = pending.destination?.leaf ?? pending.leaf
            let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
            let result = try authorization.performAuthorized(grantID: pending.review.grantID) {
                try Task.checkCancellation()
                try recoverySession.revalidate()
                guard try recovery.authenticateRecoveryArchive(archive).sameIdentity(as: archiveIdentity) else { throw NativeAgentMutationFailure.conflict }
                return Darwin.renameatx_np(renameParent.value, renameLeaf, targetParent.value, targetLeaf, flags)
            }
            guard result == 0 else { throw NativeAgentMutationFailure.conflict }
            committed = true
            try checkpoint(.afterCommit)
            guard Darwin.fsync(endpoint.value) == 0, Darwin.fsync(sourceParent.value) == 0,
                  Darwin.fsync(targetParent.value) == 0, Darwin.fsync(journal.value) == 0,
                  Darwin.fsync(recovery.descriptor.value) == 0 else { throw NativeAgentMutationFailure.unavailable }

            switch pending.review.operation {
            case .createDirectory:
                try authenticateEmptyMutationDirectory(parent: targetParent.value, leaf: targetLeaf,
                    expected: endpointIdentity, provenance: endpointProvenance)
                try requireAbsent(journal.value, "directory")
            case .moveFile:
                guard let original = pending.review.oldText else { throw NativeAgentMutationFailure.unsupportedMove }
                try authenticateMutationFile(parent: targetParent.value, leaf: targetLeaf,
                    expected: endpointIdentity, bytes: Data(original.utf8), provenance: endpointProvenance)
                try requireAbsent(sourceParent.value, pending.leaf)
            default: throw NativeAgentMutationFailure.unavailable
            }
            try verify(path: pending.parentPath, directory: true, chain: pending.parentChain)
            if let destination = pending.destination {
                try verify(path: destination.parentPath, directory: true, chain: destination.parentChain)
            }
            try authenticateMutationDirectory(parent: recovery.descriptor.value, leaf: leaf, expected: journalIdentity)
            var receipt = NativeAgentPathMutationReceipt(operation: pending.review.operation.rawValue,
                path: pending.review.path, destination: pending.destination?.path,
                byteCount: pending.review.oldText?.utf8.count,
                sha256: pending.review.oldText.map { mutationHash(Data($0.utf8)) },
                identity: .init(endpointIdentity), recoveryPath: leaf)
            let receiptBytes = try JSONEncoder().encode(receipt)
            try recoverySession.revalidate()
            _ = try createMutationFile(parent: journal.value, name: "verified.json", bytes: receiptBytes)
            guard Darwin.fsync(journal.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
            var files = ["intent.json": intentBytes, "verified.json": receiptBytes]
            if let original = pending.review.oldText { files["original"] = Data(original.utf8) }
            try recovery.rotateVerifiedRecovery(leaf: leaf, journal: journal, expected: journalIdentity, files: files, recoveryPath: &recoveryPath, archive: archive)
            if pending.review.operation == .createDirectory {
                try authenticateEmptyMutationDirectory(parent: targetParent.value, leaf: targetLeaf,
                    expected: endpointIdentity, provenance: endpointProvenance)
            } else if let original = pending.review.oldText {
                try authenticateMutationFile(parent: targetParent.value, leaf: targetLeaf,
                    expected: endpointIdentity, bytes: Data(original.utf8), provenance: endpointProvenance)
                try requireAbsent(sourceParent.value, pending.leaf)
            }
            try verify(path: pending.parentPath, directory: true, chain: pending.parentChain)
            if let destination = pending.destination {
                try verify(path: destination.parentPath, directory: true, chain: destination.parentChain)
            }
            receipt.recoveryPath = recoveryPath!
            return .init(success: true, output: try encode(receipt))
        } catch {
            let recovery = recoveryPath.map { " Recovery evidence is retained at \($0)." } ?? ""
            if committed {
                return .init(success: false, output: "The path may have changed, but final verification did not complete. Do not retry automatically; inspect both paths and recovery evidence." + recovery)
            }
            let reason: String
            if error is CancellationError { reason = "The operation was cancelled before commit." }
            else if let failure = error as? NativeAgentMutationFailure { reason = failure.localizedDescription }
            else if let failure = error as? AgentWorkspaceFailure { reason = failure.message }
            else { reason = "The path operation could not be safely completed." }
            return .init(success: false, output: reason + " Fusion did not create or move the requested path." + recovery)
        }
    }

    private func validatePathMutation(_ pending: NativeAgentPreparedMutation,
                                     sourceParent: AgentWorkspaceDescriptor, targetParent: AgentWorkspaceDescriptor,
                                     recovery: AgentWorkspaceRoot, journal: AgentWorkspaceDescriptor, journalLeaf: String,
                                     journalIdentity: AgentWorkspaceMetadata, endpointIdentity: AgentWorkspaceMetadata,
                                     endpointProvenance: Data?) throws {
        try verify(path: pending.parentPath, directory: true, chain: pending.parentChain)
        try validateMutationDestination(pending, parent: sourceParent)
        if let destination = pending.destination {
            try verify(path: destination.parentPath, directory: true, chain: destination.parentChain)
            try requireAbsent(targetParent.value, destination.leaf)
        }
        try authenticateMutationDirectory(parent: recovery.descriptor.value, leaf: journalLeaf, expected: journalIdentity)
        if pending.review.operation == .createDirectory {
            try authenticateEmptyMutationDirectory(parent: journal.value, leaf: "directory", expected: endpointIdentity, provenance: endpointProvenance)
        }
    }

    private func authenticateEmptyMutationDirectory(parent: Int32, leaf: String,
                                                    expected: AgentWorkspaceMetadata, provenance: Data?) throws {
        try authenticateMutationDirectory(parent: parent, leaf: leaf, expected: expected)
        let directory = try AgentWorkspaceDescriptor(Darwin.openat(parent, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        let actual = try directory.metadata()
        guard actual.kind == "directory", actual.sameIdentity(as: expected), actual.mode == expected.mode,
              actual.owner == expected.owner, actual.group == expected.group,
              try requirePlainMetadata(directory) == provenance else { throw NativeAgentMutationFailure.conflict }
        let streamFD = Darwin.openat(directory.value, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard streamFD >= 0 else { throw NativeAgentMutationFailure.unavailable }
        guard let stream = Darwin.fdopendir(streamFD) else {
            Darwin.close(streamFD); throw NativeAgentMutationFailure.unavailable
        }
        defer { Darwin.closedir(stream) }
        while true {
            errno = 0
            guard let entry = Darwin.readdir(stream) else {
                guard errno == 0 else { throw NativeAgentMutationFailure.unavailable }
                break
            }
            let count = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
            guard name == "." || name == ".." else { throw NativeAgentMutationFailure.conflict }
        }
        guard actual == (try directory.metadata()) else { throw NativeAgentMutationFailure.conflict }
        try authenticateMutationDirectory(parent: parent, leaf: leaf, expected: expected)
    }
}

private struct NativeAgentJournalIdentity: Encodable {
    let device: String
    let inode: String
    let kind: String
    let mode: UInt32
    let owner: UInt32
    let group: UInt32
    init(_ value: AgentWorkspaceMetadata) {
        device = String(value.device); inode = String(value.inode); kind = value.kind
        mode = UInt32(value.mode); owner = value.owner; group = value.group
    }
}

private struct NativeAgentPathMutationIntent: Encodable {
    let version = 2
    let operation: String
    let path: String
    let destination: String?
    let sourceSHA256: String?
    let endpoint: NativeAgentJournalIdentity
    let root: NativeAgentJournalIdentity
    let journal: NativeAgentJournalIdentity
    let sourceParentChain: [NativeAgentJournalIdentity]
    let destinationParentChain: [NativeAgentJournalIdentity]?
    let recovery = "Preserve all evidence if verified.json is absent. The original file snapshot is content-only; a successful move preserves the original inode and metadata at destination. Never restore over an occupied path automatically."
    init(pending: NativeAgentPreparedMutation, endpoint: AgentWorkspaceMetadata, root: AgentWorkspaceMetadata,
         journal: AgentWorkspaceMetadata, sourceHash: String?) {
        operation = pending.review.operation.rawValue; path = pending.review.path
        destination = pending.destination?.path; sourceSHA256 = sourceHash
        self.endpoint = .init(endpoint); self.root = .init(root); self.journal = .init(journal)
        sourceParentChain = pending.parentChain.map(NativeAgentJournalIdentity.init)
        destinationParentChain = pending.destination?.parentChain.map(NativeAgentJournalIdentity.init)
    }
}

private struct NativeAgentPathMutationReceipt: Encodable {
    let operation: String
    let path: String
    let destination: String?
    let byteCount: Int?
    let sha256: String?
    let identity: NativeAgentJournalIdentity
    var recoveryPath: String
    let status = "verified"
}
