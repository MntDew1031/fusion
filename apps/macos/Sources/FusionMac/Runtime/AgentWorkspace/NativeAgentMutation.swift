import CryptoKit
import Darwin
import Foundation
import FusionCore

enum NativeAgentMutationOperation: String, Equatable, Sendable {
    case createFile, replaceFile, createDirectory, moveFile, trashPath
    static let toolNames = ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath"]
}

/// Native-owned immutable review. Models never receive or mint review IDs.
struct NativeAgentMutationReview: Identifiable, Equatable, Sendable {
    let id: UUID
    let callID: String
    let grantID: String
    let path: String
    let toolName: String
    let operation: NativeAgentMutationOperation
    let destination: String?
    let sourceIdentity: ProjectFileIdentity?
    let oldText: String?
    /// Compatibility for file review clients. Path operations have no proposed
    /// contents; their UI must use `operation` and `destination` instead.
    let newText: String
    struct HunkSelection: Equatable, Sendable {
        let count: Int
        let total: Int

        var message: String {
            "Applied \(count) of \(total) changes. The remaining changes were intentionally left out. Do not propose them again unless the user asks."
        }
    }

    let selectedHunks: HunkSelection?
    var selectedHunkCount: Int? { selectedHunks?.count }
    let deleteReview: NativeAgentDeleteReview?
    var affectedPaths: [String] { deleteReview?.entries.map(\.path) ?? (destination.map { [path, $0] } ?? [path]) }

    init(call: NativeWorkspaceToolCall, oldText: String?, sourceIdentity: ProjectFileIdentity?,
         proposedText: String?, selectedHunks: HunkSelection? = nil, deleteReview: NativeAgentDeleteReview? = nil) throws {
        switch call.toolName {
        case "createFile": operation = .createFile
        case "replaceFile", "editFile": operation = .replaceFile
        case "createDirectory": operation = .createDirectory
        case "movePath": operation = .moveFile
        case "trashPath":
            guard deleteReview != nil else { throw NativeAgentDeleteFailure.unsupported }
            operation = .trashPath
        default: throw AgentWorkspaceFailure.unsupportedTool
        }
        guard (operation == .trashPath) == (deleteReview != nil) else { throw NativeAgentDeleteFailure.unsupported }
        if operation == .createFile || operation == .replaceFile {
            guard let text = proposedText ?? call.arguments.text else { throw NativeAgentMutationFailure.unavailable }
            newText = text
        } else { newText = "" }
        if operation == .moveFile {
            guard let target = call.arguments.destination else { throw NativeAgentMutationFailure.unavailable }
            destination = target
        } else { destination = nil }
        id = UUID(); callID = call.callID; grantID = call.grantID
        path = call.arguments.path; toolName = call.toolName
        self.sourceIdentity = sourceIdentity; self.oldText = oldText
        self.selectedHunks = selectedHunks
        self.deleteReview = deleteReview
    }
}

/// Minted locally after native write verification. Provider output cannot supply it.
struct NativeAgentSelectedMutationReceipt: Equatable, Sendable {
    let reviewID: UUID
    let callID: String
    let grantID: String
    let path: String
    let byteCount: Int
    let sha256: String
    let selection: NativeAgentMutationReview.HunkSelection
    var count: Int { selection.count }

    init(review: NativeAgentMutationReview, byteCount: Int, sha256: String,
         selection: NativeAgentMutationReview.HunkSelection) {
        reviewID = review.id; callID = review.callID; grantID = review.grantID; path = review.path
        self.byteCount = byteCount; self.sha256 = sha256; self.selection = selection
    }
}

/// This receipt can only be minted by the native writer after durable verification.
struct NativeAgentVerifiedMutation: Sendable {
    let reviewID: UUID
    let rootIdentity: ProjectFileIdentity
    let originalIdentity: ProjectFileIdentity?
    let committedIdentity: ProjectFileIdentity
    let originalBytes: Data?
    let committedBytes: Data
    let committedMode: UInt16
    let committedGroupID: UInt32
    let committedProvenance: Data?
    init(review: NativeAgentMutationReview, rootIdentity: ProjectFileIdentity,
         committedIdentity: ProjectFileIdentity, bytes: Data, mode: UInt16, groupID: UInt32, provenance: Data?) {
        reviewID = review.id; self.rootIdentity = rootIdentity
        originalIdentity = review.sourceIdentity; originalBytes = review.oldText.map { Data($0.utf8) }
        self.committedIdentity = committedIdentity; committedBytes = bytes
        committedMode = mode; committedGroupID = groupID; committedProvenance = provenance
    }
}

enum NativeAgentMutationDisposition: Sendable {
    case noCommit
    case verified(NativeAgentVerifiedMutation)
    case mayHaveChanged
}

struct NativeAgentMutationCommitResult: Sendable {
    let toolResult: NativeWorkspaceToolResult
    let disposition: NativeAgentMutationDisposition
    var needsFreshDeleteReview = false
}

enum NativeAgentMutationBoundary: Sendable { case recoveryReady, beforeCommit, afterCommit }
enum NativeAgentMutationFailure: Error, LocalizedError {
    case pending, conflict, reserved, unavailable, recoveryFull, recoveryMigrationLimit, metadata, unsupportedMove, ambiguousEdit, missingEdit, editedFileTooLarge
    var errorDescription: String? {
        switch self {
        case .ambiguousEdit: "The exact oldText occurs more than once. Supply a larger unique fragment; no edit was prepared."
        case .missingEdit: "The exact oldText was not found in the current file. Read it again before proposing an edit."
        case .editedFileTooLarge: "The complete edited file would exceed the 262144-byte limit. No edit was prepared."
        case .unsupportedMove: "Move supports only regular UTF-8 files up to 262144 bytes, to a different unused path with an existing parent. Directory moves and case-only renames are not enabled."
        case .recoveryFull: "The project has reached its 32 retained agent recovery records that could not be safely verified for archival. Inspect these records before writing more files."
        case .recoveryMigrationLimit: "Recovery upgrade stopped at its safety limit of 4,096 entries or 16 MiB. Your project and old recovery records are unchanged. Quit Fusion, back up the project including hidden files, and ask Fusion support to help preserve and relocate the old recovery records before retrying. Do not delete pending recovery records."
        case .metadata: "This file has ownership, ACL, extended attributes, or flags that this editing checkpoint cannot preserve."
        case .pending: "Another file change is awaiting review."
        case .conflict: "The destination changed or already exists. Current destination bytes and hash were not verified; earlier reads may be stale. A fresh read is required before any new proposal."
        case .reserved: "Fusion recovery artifacts cannot be modified by agent tools."
        case .unavailable: "The reviewed file cannot be safely written."
        }
    }
}

struct NativeAgentPreparedMutation {
    let review: NativeAgentMutationReview
    let parentPath: String
    let leaf: String
    let parentChain: [AgentWorkspaceMetadata]
    let originalIdentity: AgentWorkspaceMetadata?
    let provenance: Data?
    let destination: NativeAgentPreparedDestination?
    var deletion: NativeAgentPreparedDelete? = nil

    func selectingHunks(call: NativeWorkspaceToolCall, hunkIDs: Set<Int>) throws -> Self {
        guard review.operation == .replaceFile, review.selectedHunkCount == nil, let original = review.oldText,
              review.callID.utf8.elementsEqual(call.callID.utf8), review.grantID.utf8.elementsEqual(call.grantID.utf8),
              review.path.utf8.elementsEqual(call.arguments.path.utf8), review.toolName == call.toolName else {
            throw NativeAgentMutationFailure.unavailable
        }
        let plan = try NativeAgentMutationHunkPlan(originalText: original, proposedText: review.newText)
        let selected = try plan.selectedText(hunkIDs: hunkIDs)
        if hunkIDs.count == plan.hunks.count { return self }
        let revised = try NativeAgentMutationReview(call: call, oldText: original, sourceIdentity: review.sourceIdentity,
            proposedText: selected, selectedHunks: .init(count: hunkIDs.count, total: plan.hunks.count))
        return .init(review: revised, parentPath: parentPath, leaf: leaf, parentChain: parentChain,
            originalIdentity: originalIdentity, provenance: provenance, destination: destination)
    }
}

struct NativeAgentPreparedDestination {
    let path: String
    let parentPath: String
    let leaf: String
    let parentChain: [AgentWorkspaceMetadata]
}

extension AgentWorkspaceRoot {
    func prepareMutation(_ call: NativeWorkspaceToolCall) throws -> NativeAgentPreparedMutation {
        try call.arguments.validate(tool: call.toolName)
        let parts = call.arguments.path.split(separator: "/").map(String.init)
        guard !parts.contains(where: { AgentWorkspaceRoot.isRecoveryName($0) }) else {
            throw NativeAgentMutationFailure.reserved
        }
        let parentPath = parts.count == 1 ? "." : parts.dropLast().joined(separator: "/")
        let leaf = parts.last!
        let (parent, chain) = try open(path: parentPath, directory: true)
        try requireWritableMutationParent(parent)
        var original: String?, originalIdentity: AgentWorkspaceMetadata?
        var sourceIdentity: ProjectFileIdentity?
        var provenance: Data?
        var proposedText = call.arguments.text
        if call.toolName == "createFile" || call.toolName == "createDirectory" {
            try requireAbsent(parent.value, leaf)
        } else {
            if call.toolName == "movePath" {
                var named = stat()
                guard Darwin.fstatat(parent.value, leaf, &named, AT_SYMLINK_NOFOLLOW) == 0,
                      named.st_mode & S_IFMT == S_IFREG, named.st_nlink == 1,
                      named.st_size >= 0, named.st_size <= NativeWorkspaceToolLimits.maximumTextBytes else {
                    throw NativeAgentMutationFailure.unsupportedMove
                }
            }
            let contents = try read(path: call.arguments.path)
            if ["replaceFile", "editFile"].contains(call.toolName), mutationHash(contents.bytes) != call.arguments.expectedHash { throw NativeAgentMutationFailure.conflict }
            let (file, _) = try open(path: call.arguments.path, directory: false)
            let identity = try file.metadata()
            provenance = try requirePlainMetadata(file)
            if call.toolName != "movePath", case .project = recoveryLocation {
                try NativeAgentFileMetadata.requireReproducibleGroup(identity.group, inherited: self.identity.group)
            }
            guard identity.links == 1 else { throw NativeAgentMutationFailure.unavailable }
            guard try readMutationBytes(file) == contents.bytes else { throw NativeAgentMutationFailure.conflict }
            var metadata = stat()
            guard Darwin.fstat(file.value, &metadata) == 0 else { throw NativeAgentMutationFailure.unavailable }
            sourceIdentity = try ProjectDescriptorIdentity(metadata: metadata).fileIdentity
            original = String(decoding: contents.bytes, as: UTF8.self); originalIdentity = identity
            if call.toolName == "editFile" {
                guard let oldText = call.arguments.oldText, let newText = call.arguments.newText else { throw NativeAgentMutationFailure.missingEdit }
                proposedText = try exactNativeEdit(contents.bytes, oldText: oldText, newText: newText)
            }
        }
        let destination: NativeAgentPreparedDestination?
        if call.toolName == "movePath" {
            guard let target = call.arguments.destination,
                  call.arguments.path.compare(target, options: [.caseInsensitive, .diacriticInsensitive],
                                              locale: Locale(identifier: "en_US_POSIX")) != .orderedSame else {
                throw NativeAgentMutationFailure.unsupportedMove
            }
            let targetParts = target.split(separator: "/").map(String.init)
            guard !targetParts.contains(where: { AgentWorkspaceRoot.isRecoveryName($0) }) else {
                throw NativeAgentMutationFailure.reserved
            }
            let targetParent = targetParts.count == 1 ? "." : targetParts.dropLast().joined(separator: "/")
            guard let targetLeaf = targetParts.last else { throw AgentWorkspaceFailure.invalidPath }
            let (directory, targetChain) = try open(path: targetParent, directory: true)
            try requireWritableMutationParent(directory)
            try requireAbsent(directory.value, targetLeaf)
            try verify(path: targetParent, directory: true, chain: targetChain)
            destination = .init(path: target, parentPath: targetParent, leaf: targetLeaf, parentChain: targetChain)
        } else { destination = nil }
        try verify(path: parentPath, directory: true, chain: chain)
        return .init(review: try .init(call: call, oldText: original, sourceIdentity: sourceIdentity, proposedText: proposedText), parentPath: parentPath,
                     leaf: leaf, parentChain: chain, originalIdentity: originalIdentity, provenance: provenance, destination: destination)
    }

    func exactNativeEdit(_ original: Data, oldText: String, newText: String) throws -> String {
        let needle = Data(oldText.utf8), replacement = Data(newText.utf8)
        guard !needle.isEmpty, needle.count <= NativeWorkspaceToolLimits.maximumFragmentBytes,
              replacement.count <= NativeWorkspaceToolLimits.maximumFragmentBytes else { throw NativeAgentMutationFailure.missingEdit }
        guard let match = original.range(of: needle) else { throw NativeAgentMutationFailure.missingEdit }
        // Count overlapping occurrences too: "aa" in "aaa" is ambiguous.
        let following = match.lowerBound + 1
        if following < original.endIndex,
           original.range(of: needle, in: following..<original.endIndex) != nil { throw NativeAgentMutationFailure.ambiguousEdit }
        guard original.count - needle.count + replacement.count <= NativeWorkspaceToolLimits.maximumTextBytes else {
            throw NativeAgentMutationFailure.editedFileTooLarge
        }
        var result = Data(); result.reserveCapacity(original.count - needle.count + replacement.count)
        result.append(original.prefix(upTo: match.lowerBound)); result.append(replacement)
        result.append(original.suffix(from: match.upperBound))
        guard String(data: result, encoding: .utf8) != nil else { throw AgentWorkspaceFailure.notText }
        return String(decoding: result, as: UTF8.self)
    }

    /// All source mutations happen only here, after native review. The journal
    /// is retained in full; verified journals rotate into a protected archive.
    /// Never silently roll back an uncertain exchange.
    func commitMutation(_ pending: NativeAgentPreparedMutation,
                        authorization: NativeWorkspacePublicationFence,
                        checkpoint: @Sendable (NativeAgentMutationBoundary) throws -> Void) -> NativeAgentMutationCommitResult {
        if pending.review.operation == .trashPath {
            return .init(toolResult: .init(success: false, output: "Delete requires the native Trash writer. No file was written."),
                         disposition: .noCommit)
        }
        if pending.review.operation == .createDirectory || pending.review.operation == .moveFile {
            // Open buffers remain excluded from path operations. Conservatively retain
            // uncertainty here; only file replacement produces an editor receipt.
            return .init(toolResult: commitPathMutation(pending, authorization: authorization, checkpoint: checkpoint),
                         disposition: .mayHaveChanged)
        }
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
            let (parent, _) = try open(path: pending.parentPath, directory: true)
            try validateMutationDestination(pending, parent: parent)
            try recoverySession.revalidate()
            let recoveryLeaf = ".fusion-agent-recovery-" + pending.review.id.uuidString.lowercased()
            guard Darwin.mkdirat(recovery.descriptor.value, recoveryLeaf, 0o700) == 0 else { throw NativeAgentMutationFailure.unavailable }
            recoveryPath = recoveryLeaf
            let journal = try AgentWorkspaceDescriptor(Darwin.openat(recovery.descriptor.value, recoveryLeaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
            let journalIdentity = try journal.metadata()
            let newBytes = Data(pending.review.newText.utf8)
            let stage = try createMutationFile(parent: journal.value, name: "proposed", bytes: newBytes)
            if let originalIdentity = pending.originalIdentity {
                guard Darwin.fchown(stage.value, originalIdentity.owner, originalIdentity.group) == 0,
                      Darwin.fchmod(stage.value, originalIdentity.mode & 0o777) == 0, Darwin.fsync(stage.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
            }
            let stageProvenance = try requirePlainMetadata(stage)
            let stageIdentity = try stage.metadata()
            if let original = pending.review.oldText {
                _ = try createMutationFile(parent: journal.value, name: "original", bytes: Data(original.utf8))
            }
            struct Intent: Encodable {
                let version = 1
                let operation: String
                let path: String
                let expectedHash: String?
                let proposedHash: String
                let recovery: String
            }
            let intent = Intent(operation: pending.review.toolName, path: pending.review.path,
                expectedHash: pending.review.oldText.map { mutationHash(Data($0.utf8)) },
                proposedHash: mutationHash(newBytes), recovery: "original is the reviewed snapshot; after replacement proposed contains the displaced file. Preserve all files if verification is absent.")
            let intentBytes = try JSONEncoder().encode(intent)
            _ = try createMutationFile(parent: journal.value, name: "intent.json", bytes: intentBytes)
            guard Darwin.fsync(journal.value) == 0, Darwin.fsync(parent.value) == 0, Darwin.fsync(recovery.descriptor.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
            try checkpoint(.recoveryReady)
            try Task.checkCancellation()
            try verify(path: pending.parentPath, directory: true, chain: pending.parentChain)
            try validateMutationDestination(pending, parent: parent)
            try authenticateMutationDirectory(parent: recovery.descriptor.value, leaf: recoveryLeaf, expected: journalIdentity)
            try authenticateMutationFile(parent: journal.value, leaf: "proposed", expected: stageIdentity, bytes: newBytes)
            try checkpoint(.beforeCommit)
            try Task.checkCancellation()
            // Recheck after test/coordination hook, immediately before syscall.
            try verify(path: pending.parentPath, directory: true, chain: pending.parentChain)
            try validateMutationDestination(pending, parent: parent)
            try authenticateMutationDirectory(parent: recovery.descriptor.value, leaf: recoveryLeaf, expected: journalIdentity)
            try authenticateMutationFile(parent: journal.value, leaf: "proposed", expected: stageIdentity, bytes: newBytes)
            try recoverySession.revalidate()
            let archive = try recovery.recoveryArchive(create: true)
            let archiveIdentity = try recovery.authenticateRecoveryArchive(archive)
            try verify(path: pending.parentPath, directory: true, chain: pending.parentChain)
            try validateMutationDestination(pending, parent: parent)
            try authenticateMutationDirectory(parent: recovery.descriptor.value, leaf: recoveryLeaf, expected: journalIdentity)
            try authenticateMutationFile(parent: journal.value, leaf: "proposed", expected: stageIdentity, bytes: newBytes)
            let flags = UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
                | UInt32(pending.review.toolName == "createFile" ? RENAME_EXCL : RENAME_SWAP)
            let renamed = try authorization.performAuthorized(grantID: pending.review.grantID) {
                try Task.checkCancellation()
                try recoverySession.revalidate()
                guard try recovery.authenticateRecoveryArchive(archive).sameIdentity(as: archiveIdentity) else { throw NativeAgentMutationFailure.conflict }
                return Darwin.renameatx_np(journal.value, "proposed", parent.value, pending.leaf, flags)
            }
            guard renamed == 0 else {
                throw NativeAgentMutationFailure.conflict
            }
            committed = true
            try checkpoint(.afterCommit)
            // No cancellation can be reported as a clean failure after this point.
            guard Darwin.fsync(parent.value) == 0, Darwin.fsync(journal.value) == 0, Darwin.fsync(recovery.descriptor.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
            try authenticateMutationFile(parent: parent.value, leaf: pending.leaf, expected: stageIdentity, bytes: newBytes)
            if let originalIdentity = pending.originalIdentity, let oldText = pending.review.oldText {
                try authenticateMutationFile(parent: journal.value, leaf: "proposed", expected: originalIdentity, bytes: Data(oldText.utf8))
            }
            try authenticateMutationDirectory(parent: recovery.descriptor.value, leaf: recoveryLeaf, expected: journalIdentity)
            try verify(path: pending.parentPath, directory: true, chain: pending.parentChain)
            try recoverySession.revalidate()
            _ = try createMutationFile(parent: journal.value, name: "verified.json", bytes: Data("{\"verified\":true}".utf8))
            guard Darwin.fsync(journal.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
            struct Receipt: Encodable {
                let path: String; let byteCount: Int; let sha256: String; let recoveryPath: String
                let selectedHunkCount: Int?
                let message: String?
                let status = "written-and-verified"
            }
            var rootStat = stat(), committedStat = stat()
            guard Darwin.fstat(descriptor.value, &rootStat) == 0,
                  Darwin.fstat(stage.value, &committedStat) == 0 else { throw NativeAgentMutationFailure.unavailable }
            let verified = try NativeAgentVerifiedMutation(review: pending.review,
                rootIdentity: ProjectDescriptorIdentity(metadata: rootStat).fileIdentity,
                committedIdentity: ProjectDescriptorIdentity(metadata: committedStat).fileIdentity, bytes: newBytes,
                mode: UInt16(stageIdentity.mode & 0o777), groupID: UInt32(stageIdentity.group), provenance: stageProvenance)
            var journalFiles = ["intent.json": intentBytes, "verified.json": Data("{\"verified\":true}".utf8)]
            if let original = pending.review.oldText {
                journalFiles["original"] = Data(original.utf8)
                journalFiles["proposed"] = Data(original.utf8)
            }
            try recovery.rotateVerifiedRecovery(leaf: recoveryLeaf, journal: journal, expected: journalIdentity,
                files: journalFiles, recoveryPath: &recoveryPath, archive: archive)
            try authenticateMutationFile(parent: parent.value, leaf: pending.leaf, expected: stageIdentity, bytes: newBytes)
            try verify(path: pending.parentPath, directory: true, chain: pending.parentChain)
            let sha256 = mutationHash(newBytes)
            let partial = pending.review.selectedHunks.map {
                NativeAgentSelectedMutationReceipt(review: pending.review, byteCount: newBytes.count, sha256: sha256, selection: $0)
            }
            return .init(toolResult: .init(success: true, output: try encode(Receipt(path: pending.review.path,
                byteCount: newBytes.count, sha256: sha256, recoveryPath: recoveryPath!,
                selectedHunkCount: partial?.count, message: partial?.selection.message)), selectedMutation: partial), disposition: .verified(verified))
        } catch {
            let location = recoveryPath.map { " Recovery files are retained at \($0)." } ?? ""
            if committed {
                return .init(toolResult: .init(success: false, output: "The file may have changed, but final verification did not complete. Do not retry automatically; inspect the destination and recovery files." + location), disposition: .mayHaveChanged)
            }
            let reason: String
            if error is CancellationError { reason = "The operation was cancelled before commit." }
            else if let failure = error as? NativeAgentMutationFailure { reason = failure.localizedDescription }
            else if let failure = error as? AgentWorkspaceFailure { reason = failure.message }
            else { reason = "The file could not be safely written." }
            return .init(toolResult: .init(success: false, output: reason + " No destination file was written by this attempt." + location), disposition: .noCommit)
        }
    }

    func acquireRecoveryLock(authorization: NativeWorkspacePublicationFence, grantID: String) throws -> AgentWorkspaceDescriptor {
        try? installGitRecoveryExcludes(onlyIfRecoveryExists: false) {
            !Task.isCancelled && authorization.authorize(grantID: grantID)
        }
        try validate()
        guard !Task.isCancelled, authorization.authorize(grantID: grantID) else { throw CancellationError() }
        let file = try AgentWorkspaceDescriptor(Darwin.openat(descriptor.value, ".fusion-agent-recovery-lock",
            O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600))
        let metadata = try file.metadata()
        guard metadata.kind == "file", metadata.links == 1, metadata.owner == geteuid(),
              metadata.size == 0, metadata.mode & 0o777 == 0o600,
              flock(file.value, LOCK_EX | LOCK_NB) == 0 else { throw NativeAgentMutationFailure.unavailable }
        return file
    }
    static let recoveryArchiveName = ".fusion-agent-recovery-archive"

    func requireRecoveryCapacity(allowLegacyRotation: Bool = true) throws {
        let all = try entries(path: ".", includeRecovery: true)
        var retained = all.filter {
            $0.name.lowercased().hasPrefix(".fusion-agent-recovery-") && $0.name.lowercased() != ".fusion-agent-recovery-lock"
        }
        if retained.contains(where: { $0.name == Self.recoveryArchiveName }) {
            _ = try recoveryArchive(create: false)
            retained.removeAll { $0.name == Self.recoveryArchiveName }
        }
        guard retained.count >= 32 else { return }
        guard allowLegacyRotation else { throw NativeAgentMutationFailure.recoveryFull }
        // Legacy markers are not authority. Re-observe complete v1 journals and
        // the actual current destination; archive intact, never delete evidence.
        var activeCount = retained.count, unverifiedCount = 0
        for item in retained {
            try Task.checkCancellation()
            guard let settled = try? NativeGitRecoveryMetadata(budget: ProjectResourceBudget())
                .settledLegacyJournal(root: self, leaf: item.name) else {
                unverifiedCount += 1
                if unverifiedCount >= 32 { throw NativeAgentMutationFailure.recoveryFull }
                continue
            }
            let journal = try AgentWorkspaceDescriptor(Darwin.openat(descriptor.value, item.name,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
            var path: String? = item.name
            try rotateVerifiedRecovery(leaf: item.name, journal: journal, expected: settled.identity,
                files: settled.files, recoveryPath: &path)
            activeCount -= 1
            if activeCount < 32 { return }
        }
        throw NativeAgentMutationFailure.recoveryFull
    }

    func recoveryArchive(create: Bool) throws -> AgentWorkspaceDescriptor {
        if create, Darwin.mkdirat(descriptor.value, Self.recoveryArchiveName, 0o700) != 0, errno != EEXIST {
            throw NativeAgentMutationFailure.unavailable
        }
        let archive = try AgentWorkspaceDescriptor(Darwin.openat(descriptor.value, Self.recoveryArchiveName,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        _ = try authenticateRecoveryArchive(archive)
        return archive
    }

    func authenticateRecoveryArchive(_ archive: AgentWorkspaceDescriptor) throws -> AgentWorkspaceMetadata {
        let metadata = try archive.metadata()
        guard metadata.kind == "directory", metadata.device == identity.device,
              metadata.owner == geteuid(), metadata.mode & 0o700 == 0o700,
              metadata.mode & 0o7022 == 0 else { throw NativeAgentMutationFailure.metadata }
        _ = try requirePlainMetadata(archive)
        try authenticateMutationDirectory(parent: descriptor.value, leaf: Self.recoveryArchiveName, expected: metadata)
        return metadata
    }

    /// Caller holds the recovery lock and has verified the publication. No
    /// pathname marker can invoke this without exact, revalidated file contents.
    func rotateVerifiedRecovery(leaf: String, journal: AgentWorkspaceDescriptor, expected: AgentWorkspaceMetadata,
                                files: [String: Data], recoveryPath: inout String?,
                                archive preparedArchive: AgentWorkspaceDescriptor? = nil,
                                deleteProof: NativeAgentDeleteArchiveProof? = nil) throws {
        func authenticateContents() throws {
            if let deleteProof { try deleteProof.authenticate(journal: journal, files: files) }
            else { try authenticateRecoveryContents(journal, files: files) }
        }
        try validate()
        guard try journal.metadata().sameIdentity(as: expected) else { throw NativeAgentMutationFailure.conflict }
        try authenticateMutationDirectory(parent: descriptor.value, leaf: leaf, expected: expected)
        try authenticateContents()
        let archive = try preparedArchive ?? recoveryArchive(create: true)
        let archiveIdentity = try authenticateRecoveryArchive(archive)
        try authenticateMutationDirectory(parent: descriptor.value, leaf: leaf, expected: expected)
        try authenticateMutationDirectory(parent: descriptor.value, leaf: Self.recoveryArchiveName, expected: archiveIdentity)
        let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
        func move() -> Int32 { Darwin.renameatx_np(descriptor.value, leaf, archive.value, leaf, flags) }
        let result = try deleteProof?.authorizeArchiveRename(move) ?? move()
        guard result == 0 else {
            throw NativeAgentMutationFailure.conflict
        }
        recoveryPath = Self.recoveryArchiveName + "/" + leaf
        guard Darwin.fsync(journal.value) == 0, Darwin.fsync(archive.value) == 0,
              Darwin.fsync(descriptor.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
        try validate()
        try authenticateMutationDirectory(parent: descriptor.value, leaf: Self.recoveryArchiveName, expected: archiveIdentity)
        try authenticateMutationDirectory(parent: archive.value, leaf: leaf, expected: expected)
        _ = try authenticateRecoveryArchive(archive)
        try authenticateContents()
    }

    private func authenticateRecoveryContents(_ journal: AgentWorkspaceDescriptor, files: [String: Data]) throws {
        let metadata = try journal.metadata()
        guard metadata.kind == "directory", metadata.owner == geteuid(), metadata.mode & 0o7777 == 0o700,
              !files.isEmpty, files.count <= 4 else { throw NativeAgentMutationFailure.metadata }
        _ = try requirePlainMetadata(journal)
        let fd = Darwin.openat(journal.value, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NativeAgentMutationFailure.unavailable }
        guard let stream = Darwin.fdopendir(fd) else { Darwin.close(fd); throw NativeAgentMutationFailure.unavailable }
        defer { Darwin.closedir(stream) }
        var names = Set<String>()
        while true {
            errno = 0
            guard let entry = Darwin.readdir(stream) else {
                guard errno == 0 else { throw NativeAgentMutationFailure.unavailable }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
            }
            guard let name else { throw NativeAgentMutationFailure.metadata }
            if name == "." || name == ".." { continue }
            guard files[name] != nil, names.insert(name).inserted else { throw NativeAgentMutationFailure.metadata }
        }
        guard names == Set(files.keys) else { throw NativeAgentMutationFailure.conflict }
        for (name, bytes) in files {
            let file = try AgentWorkspaceDescriptor(Darwin.openat(journal.value, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
            let expected = try file.metadata()
            try authenticateMutationFile(parent: journal.value, leaf: name, expected: expected, bytes: bytes)
        }
    }
    func requirePlainMetadata(_ file: AgentWorkspaceDescriptor) throws -> Data? {
        try NativeAgentFileMetadata.requirePlainMetadata(file.value)
    }
    func requireWritableMutationParent(_ directory: AgentWorkspaceDescriptor) throws {
        guard faccessat(directory.value, ".", W_OK | X_OK, AT_EACCESS) == 0 else {
            throw NativeAgentMutationFailure.unavailable
        }
    }
    func validateMutationDestination(_ pending: NativeAgentPreparedMutation, parent: AgentWorkspaceDescriptor) throws {
        if let identity = pending.originalIdentity, let text = pending.review.oldText {
            var named = stat()
            guard Darwin.fstatat(parent.value, pending.leaf, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  AgentWorkspaceMetadata(named) == identity else { throw NativeAgentMutationFailure.conflict }
            try authenticateMutationFile(parent: parent.value, leaf: pending.leaf, expected: identity, bytes: Data(text.utf8))
        } else { try requireAbsent(parent.value, pending.leaf) }
    }
    func requireAbsent(_ parent: Int32, _ leaf: String) throws {
        var value = stat()
        guard Darwin.fstatat(parent, leaf, &value, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw NativeAgentMutationFailure.conflict }
    }
    func createMutationFile(parent: Int32, name: String, bytes: Data) throws -> AgentWorkspaceDescriptor {
        let file = try AgentWorkspaceDescriptor(Darwin.openat(parent, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                try Task.checkCancellation()
                let count = Darwin.write(file.value, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw NativeAgentMutationFailure.unavailable }
                offset += count
            }
        }
        guard Darwin.fsync(file.value) == 0 else { throw NativeAgentMutationFailure.unavailable }
        return file
    }
    func readMutationBytes(_ file: AgentWorkspaceDescriptor) throws -> Data {
        let before = try file.metadata()
        guard before.kind == "file", before.links == 1, before.size >= 0, before.size <= NativeWorkspaceToolLimits.maximumTextBytes else { throw NativeAgentMutationFailure.unavailable }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        var offset: off_t = 0
        while true {
            let count = Darwin.pread(file.value, &buffer, buffer.count, offset)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw NativeAgentMutationFailure.unavailable }
            if count == 0 { break }
            guard result.count + count <= NativeWorkspaceToolLimits.maximumTextBytes else { throw NativeAgentMutationFailure.unavailable }
            result.append(contentsOf: buffer.prefix(count)); offset += off_t(count)
        }
        guard before == (try file.metadata()), result.count == before.size else { throw NativeAgentMutationFailure.conflict }
        return result
    }
    func authenticateMutationFile(parent: Int32, leaf: String, expected: AgentWorkspaceMetadata, bytes: Data) throws {
        var named = stat()
        guard Darwin.fstatat(parent, leaf, &named, AT_SYMLINK_NOFOLLOW) == 0,
              AgentWorkspaceMetadata(named).sameIdentity(as: expected), named.st_mode == expected.mode, named.st_uid == expected.owner, named.st_gid == expected.group, named.st_nlink == 1 else { throw NativeAgentMutationFailure.conflict }
        let file = try AgentWorkspaceDescriptor(Darwin.openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
        _ = try requirePlainMetadata(file)
        guard try file.metadata().sameIdentity(as: expected), try readMutationBytes(file) == bytes else { throw NativeAgentMutationFailure.conflict }
        guard Darwin.fstatat(parent, leaf, &named, AT_SYMLINK_NOFOLLOW) == 0,
              AgentWorkspaceMetadata(named).sameIdentity(as: expected) else { throw NativeAgentMutationFailure.conflict }
    }
    func authenticateMutationDirectory(parent: Int32, leaf: String, expected: AgentWorkspaceMetadata) throws {
        var named = stat()
        guard Darwin.fstatat(parent, leaf, &named, AT_SYMLINK_NOFOLLOW) == 0,
              AgentWorkspaceMetadata(named).sameIdentity(as: expected) else { throw NativeAgentMutationFailure.conflict }
    }
    func mutationHash(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
}

/// Shared plain-file boundary used by agent writes and local checkpoint restore.
enum NativeAgentFileMetadata {
    static let systemProvenanceAttribute = Data("com.apple.provenance".utf8)

    static func requireReproducibleGroup(_ group: gid_t, inherited: gid_t) throws {
        if group == inherited || group == getegid() || geteuid() == 0 { return }
        let count = getgroups(0, nil)
        guard count > 0 else { throw NativeAgentMutationFailure.metadata }
        var groups = [gid_t](repeating: 0, count: Int(count))
        let actual = getgroups(count, &groups)
        guard actual > 0, groups.prefix(Int(actual)).contains(group) else { throw NativeAgentMutationFailure.metadata }
    }

    static func requirePlainMetadata(_ descriptor: Int32, stripPickerMarker: Bool = false) throws -> Data? {
        var value = stat()
        guard Darwin.fstat(descriptor, &value) == 0, value.st_uid == geteuid(),
              value.st_flags == 0, value.st_mode & 0o7000 == 0 else { throw NativeAgentMutationFailure.metadata }
        let provenance = try readProvenance(descriptor, stripPickerMarker: stripPickerMarker)
        try requireEmptyACL(descriptor)
        return provenance
    }

    /// ACL-only validation for stores with their own flag and xattr policies.
    static func requireEmptyACL(_ descriptor: Int32) throws {
        errno = 0
        guard let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT { return }
            throw NativeAgentMutationFailure.metadata
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        guard acl_valid(acl) == 0, acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == -1, errno == EINVAL else { throw NativeAgentMutationFailure.metadata }
    }
    static func provenancePresent(in names: [UInt8], stripPickerMarker: Bool) throws -> Bool {
        if names.isEmpty { return false }
        let attributes = names.dropLast().split(separator: 0, omittingEmptySubsequences: false)
        let provenance = systemProvenanceAttribute
        let pickerMarker = Array("com.apple.macl".utf8)
        // A picker access marker is local authorization, never copy it or read its value.
        guard names.last == 0, Set(attributes).count == attributes.count,
              attributes.allSatisfy({ $0.elementsEqual(provenance) || (stripPickerMarker && $0.elementsEqual(pickerMarker)) })
        else { throw NativeAgentMutationFailure.metadata }
        return attributes.contains(where: { $0.elementsEqual(provenance) })
    }

    private static func readProvenance(_ descriptor: Int32, stripPickerMarker: Bool = false) throws -> Data? {
        let count = flistxattr(descriptor, nil, 0, 0)
        guard count >= 0, count <= 1024 else { throw NativeAgentMutationFailure.metadata }
        if count == 0 { return nil }
        var names = [CChar](repeating: 0, count: count)
        guard flistxattr(descriptor, &names, count, 0) == count else { throw NativeAgentMutationFailure.metadata }
        let nameBytes = names.map { UInt8(bitPattern: $0) }
        guard try provenancePresent(in: nameBytes, stripPickerMarker: stripPickerMarker) else { return nil }
        let size = fgetxattr(descriptor, "com.apple.provenance", nil, 0, 0, 0)
        // The value is informational in old receipts. macOS manages it on each inode.
        guard size >= 0, size <= 256 else { return nil }
        var bytes = [UInt8](repeating: 0, count: max(size, 1))
        guard fgetxattr(descriptor, "com.apple.provenance", &bytes, size, 0, 0) == size else { return nil }
        return Data(bytes.prefix(size))
    }
}
