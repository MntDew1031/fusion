import CryptoKit
import Darwin
import Foundation
import FusionCore

/// A separate, session-only agent grant. Project tree/preview grants are never
/// accepted here. The caller supplies a fresh, explicitly selected folder URL.
actor NativeAgentWorkspaceHost {
    nonisolated static let advertisedToolNames = ["listDirectory", "readFile", "readFileRange", "searchFiles"]
    nonisolated let grantID = UUID().uuidString.lowercased()
    nonisolated let displayName: String
    nonisolated let rootURL: URL
    nonisolated let rootIdentity: ProjectFileIdentity
    private var root: AgentWorkspaceRoot?
    nonisolated let enabledToolNames: [String]
    private var pendingMutation: NativeAgentPreparedMutation?
    private var deleteInProgress = false
    private let deleteRecycler: @Sendable (URL) async -> URL?
    private var pendingEnforcesProtectedPaths = true
    private var pendingOutsideAuthority: NativeAgentOutsideMutationAuthority?
    private var pendingOutsideMutation: NativeAgentPreparedOutsideMutation?
    private let protectedPaths: NativeAgentProtectedPaths
    private let mutationCheckpoint: @Sendable (NativeAgentMutationBoundary) throws -> Void

    init(rootURL: URL, allowsEditing: Bool = false,
         recoveryLocation: NativeAgentRecoveryLocation = .project,
         protectedPaths: NativeAgentProtectedPaths = .fusionPrivateStorage,
         mutationCheckpoint: @escaping @Sendable (NativeAgentMutationBoundary) throws -> Void = { _ in },
         deleteRecycler: @escaping @Sendable (URL) async -> URL? = { await NativeAgentDeleteTrash.recycle($0) }) throws {
        try protectedPaths.validateGrantRoot(rootURL)
        let grant = try AgentWorkspaceRoot(url: rootURL, recoveryProtection: protectedPaths.recoveryOnly, recoveryLocation: recoveryLocation)
        try protectedPaths.validateGrantRoot(rootURL, openedRootDescriptor: grant.descriptor.value)
        root = grant
        self.rootURL = rootURL
        self.protectedPaths = protectedPaths
        enabledToolNames = Self.advertisedToolNames + (allowsEditing ? NativeAgentMutationOperation.toolNames : [])
        self.mutationCheckpoint = mutationCheckpoint
        self.deleteRecycler = deleteRecycler
        var metadata = stat()
        guard Darwin.fstat(grant.descriptor.value, &metadata) == 0 else { throw AgentWorkspaceFailure.unavailable }
        rootIdentity = try ProjectDescriptorIdentity(metadata: metadata).fileIdentity
        displayName = rootURL.lastPathComponent
    }

    func revoke() async { pendingMutation = nil; pendingOutsideMutation = nil; pendingOutsideAuthority = nil; root = nil }

    func makeOutsideMutationAuthority(for call: NativeWorkspaceToolCall) throws -> NativeAgentOutsideMutationAuthority {
        guard let root else { throw AgentWorkspaceFailure.revoked }
        guard call.grantID == grantID, enabledToolNames.contains(call.toolName) else { throw AgentWorkspaceFailure.invalidGrant }
        try root.validate()
        return try NativeAgentOutsideMutationAuthority(call: call, projectRoot: root.url, protectedPaths: protectedPaths)
    }

    func prepareMutation(_ call: NativeWorkspaceToolCall, allowOutsidePaths: Bool = false,
                         enforceProtectedPaths: Bool? = nil,
                         outsideAuthority: NativeAgentOutsideMutationAuthority? = nil) async throws -> NativeAgentMutationReview {
        try Task.checkCancellation()
        guard let root else { throw AgentWorkspaceFailure.revoked }
        guard !deleteInProgress, pendingMutation == nil, pendingOutsideMutation == nil else { throw NativeAgentMutationFailure.pending }
        guard call.grantID == grantID, NativeWorkspaceToolLimits.validID(call.callID),
              enabledToolNames.contains(call.toolName), NativeAgentMutationOperation.toolNames.contains(call.toolName) else {
            throw AgentWorkspaceFailure.unsupportedTool
        }
        if call.toolName == "trashPath" {
            // Delete always stays inside this exact grant, including Full access.
            try call.arguments.validate(tool: call.toolName)
            let prepared = try root.prepareDelete(call, policy: protectedPaths)
            pendingMutation = prepared
            pendingEnforcesProtectedPaths = true
            return prepared.review
        }
        try call.arguments.validate(tool: call.toolName, allowAbsolutePaths: allowOutsidePaths)
        // Preserve the historical Full access call shape; restricted outside
        // callers explicitly request enforcement and provide exact folder consent.
        let enforce = enforceProtectedPaths ?? !allowOutsidePaths
        if allowOutsidePaths, NativeAgentOutsideWorkspace.handlesCall(call) {
            if enforce {
                try root.validate()
                guard let outsideAuthority else { throw NativeAgentMutationFailure.unavailable }
                try outsideAuthority.consume(for: call, projectRoot: root.url)
            }
            let prepared = try NativeAgentOutsideWorkspace.prepareMutation(call, root: root,
                protectedPaths: enforce ? protectedPaths : protectedPaths.recoveryOnly)
            pendingOutsideMutation = prepared
            pendingEnforcesProtectedPaths = enforce
            pendingOutsideAuthority = enforce ? outsideAuthority : nil
            return prepared.review
        }
        if enforce {
            try Self.validateProjectMutationPaths(path: call.arguments.path, destination: call.arguments.destination,
                                                  root: root.url, policy: protectedPaths)
        }
        let prepared = try root.prepareMutation(call)
        pendingMutation = prepared
        pendingEnforcesProtectedPaths = enforce
        return prepared.review
    }

    private static func validateProjectMutationPaths(path: String, destination: String?, root: URL,
                                                     policy: NativeAgentProtectedPaths) throws {
        try policy.validateRestrictedWrite(root.appendingPathComponent(path), projectRoot: root)
        if let destination {
            try policy.validateRestrictedWrite(root.appendingPathComponent(destination), projectRoot: root)
        }
    }

    func cancelPendingMutation(reviewID: UUID) {
        if pendingMutation?.review.id == reviewID {
            pendingMutation = nil
            pendingEnforcesProtectedPaths = true
        }
        if pendingOutsideMutation?.review.id == reviewID { pendingOutsideMutation = nil; pendingOutsideAuthority = nil }
    }

    func mutationHunkPlan(reviewID: UUID) throws -> NativeAgentMutationHunkPlan? {
        try Task.checkCancellation()
        if let review = pendingOutsideMutation?.review, review.id == reviewID {
            guard let original = review.oldText, review.operation == .replaceFile else { return nil }
            return try NativeAgentMutationHunkPlan(originalText: original, proposedText: review.newText)
        }
        guard let review = pendingMutation?.review, review.id == reviewID else {
            throw NativeAgentMutationFailure.unavailable
        }
        guard let original = review.oldText, review.operation == .replaceFile else { return nil }
        return try NativeAgentMutationHunkPlan(originalText: original, proposedText: review.newText)
    }

    func selectMutationHunks(reviewID: UUID, call: NativeWorkspaceToolCall,
                             hunkIDs: Set<Int>) throws -> NativeAgentMutationReview {
        try Task.checkCancellation()
        guard let root else { throw NativeAgentMutationFailure.unavailable }
        if let pendingOutsideMutation, pendingOutsideMutation.review.id == reviewID {
            let selected = try pendingOutsideMutation.selectingHunks(call: call, hunkIDs: hunkIDs)
            self.pendingOutsideMutation = selected
            return selected.review
        }
        guard let pendingMutation, pendingMutation.review.id == reviewID else {
            throw NativeAgentMutationFailure.unavailable
        }
        try root.validate()
        try root.verify(path: pendingMutation.parentPath, directory: true, chain: pendingMutation.parentChain)
        let (parent, _) = try root.open(path: pendingMutation.parentPath, directory: true)
        try root.validateMutationDestination(pendingMutation, parent: parent)
        let selected = try pendingMutation.selectingHunks(call: call, hunkIDs: hunkIDs)
        self.pendingMutation = selected
        return selected.review
    }

    struct SavedDeletion: Sendable {
        fileprivate let store: NativeProjectCheckpointStore
        fileprivate let checkpoint: NativeProjectCheckpointStore.Checkpoint
        fileprivate let reviewID: UUID
        fileprivate let absent: NativeProjectCheckpointFile
    }

    func saveDeleteCheckpoint(reviewID: UUID, authorization: NativeWorkspacePublicationFence,
                              store: NativeProjectCheckpointStore, profileID: LocalProfileID,
                              chatID: UUID, turnID: String) async throws -> SavedDeletion {
        guard let root, let pending = pendingMutation, pending.review.id == reviewID,
              pending.review.operation == .trashPath, let identity = pending.review.sourceIdentity,
              authorization.authorize(grantID: grantID) else { throw NativeAgentDeleteFailure.changed }
        let components = try pending.review.path.split(separator: "/").map {
            try ProjectRawName(bytes: Data($0.utf8))
        }
        let path = try ProjectRelativePath(components: components)
        let before = try NativeProjectCheckpointFiles.capture(root: root.descriptor.value,
            expectedRoot: rootIdentity, path: path, expectedFileIdentity: identity) {
                guard authorization.authorize(grantID: self.grantID) else { throw NativeRuntimeError.cancelled }
            }
        try root.validateDelete(pending, policy: protectedPaths)
        let absent = NativeProjectCheckpointFile(path: path, data: nil, mode: nil)
        let saved = try await store.createDurablyVerified(project: .init(profileID: profileID, rootIdentity: rootIdentity),
            files: [before], plannedAfter: [absent], chatID: chatID.uuidString, turnID: turnID,
            deletionCallID: pending.review.callID)
        try Task.checkCancellation()
        guard self.root === root, pendingMutation?.review.id == reviewID,
              authorization.authorize(grantID: grantID) else { throw NativeAgentDeleteFailure.changed }
        try root.validateDelete(pending, policy: protectedPaths)
        return .init(store: store, checkpoint: saved, reviewID: reviewID, absent: absent)
    }

    func commitMutation(reviewID: UUID, authorization: NativeWorkspacePublicationFence) async -> NativeWorkspaceToolResult {
        await commitMutationWithSettlement(reviewID: reviewID, authorization: authorization).toolResult
    }

    func commitMutationWithSettlement(
        reviewID: UUID, authorization: NativeWorkspacePublicationFence,
        checkpointStore: NativeProjectCheckpointStore? = nil, profileID: LocalProfileID? = nil,
        chatID: String? = nil, turnID: String? = nil, savedDeletion: SavedDeletion? = nil
    ) async -> NativeAgentMutationCommitResult {
        if let root, let pendingOutside = pendingOutsideMutation, pendingOutside.review.id == reviewID {
            let authority = pendingOutsideAuthority
            let enforce = pendingEnforcesProtectedPaths
            pendingOutsideMutation = nil; pendingOutsideAuthority = nil; pendingEnforcesProtectedPaths = true
            do {
                if enforce { try root.validate() }
                try authority?.revalidate()
            } catch {
                return .init(toolResult: .init(success: false, output: "The outside folder consent changed. No file was written."), disposition: .noCommit)
            }
            return NativeAgentOutsideWorkspace.commitMutation(
                pendingOutside, root: root, protectedPaths: enforce ? protectedPaths : protectedPaths.recoveryOnly, authorization: authorization,
                revalidateAuthority: {
                    if enforce { try root.validate() }
                    try authority?.revalidate()
                }
            )
        }
        guard let root, let pending = pendingMutation, pending.review.id == reviewID else {
            return .init(toolResult: .init(success: false, output: "The reviewed change is no longer active. No file was written."),
                         disposition: .noCommit)
        }
        if pending.review.operation == .trashPath {
            if let savedDeletion, savedDeletion.reviewID != reviewID {
                return .init(toolResult: .init(success: false, output: "The undo copy belongs to a different review."),
                             disposition: .noCommit)
            }
            pendingMutation = nil; pendingEnforcesProtectedPaths = true
            deleteInProgress = true
            defer { deleteInProgress = false }
            do {
                let stage = try root.makeDeleteStage(pending, policy: protectedPaths,
                    authorization: authorization, checkpoint: mutationCheckpoint)
                do {
                    try stage.publish(checkpoint: mutationCheckpoint)
                    try stage.validateBeforeRecycle()
                    let destination = await deleteRecycler(stage.itemURL)
                    guard self.root === root, !Task.isCancelled,
                          authorization.authorize(grantID: grantID) else { throw CancellationError() }
                    let result = try stage.finish(recycledTo: destination)
                    if result.toolResult.success, let savedDeletion {
                        _ = try? await savedDeletion.store.markVerified(id: savedDeletion.checkpoint.id,
                            project: savedDeletion.checkpoint.project, expectedAfter: [savedDeletion.absent])
                    }
                    return result
                } catch { return stage.failure(error) }
            } catch {
                let reason = (error as? LocalizedError)?.errorDescription ?? "The reviewed delete could not be prepared safely."
                return .init(toolResult: .init(success: false, output: reason + " No project item was moved or deleted."),
                             disposition: .noCommit, needsFreshDeleteReview: NativeAgentDeleteFailure.isStaleReview(error))
            }
        }
        let enforceProtectedPaths = pendingEnforcesProtectedPaths
        let saved: NativeProjectCheckpointStore.Checkpoint?
        let after: [NativeProjectCheckpointFile]
        do {
            if enforceProtectedPaths {
                try Self.validateProjectMutationPaths(path: pending.review.path, destination: pending.review.destination,
                                                      root: root.url, policy: protectedPaths)
            }
            if let checkpointStore, let profileID, pending.review.operation != .createDirectory {
                let images = try checkpointImages(for: pending, root: root)
                let key = NativeProjectCheckpointStore.ProjectKey(profileID: profileID, rootIdentity: rootIdentity)
                saved = try await checkpointStore.create(project: key, files: images.before, plannedAfter: images.after,
                                                         chatID: chatID, turnID: turnID)
                after = images.after
                guard !Task.isCancelled, self.root === root, pendingMutation?.review.id == reviewID,
                      authorization.authorize(grantID: grantID),
                      try checkpointImages(for: pending, root: root).before == images.before else {
                    throw NativeAgentMutationFailure.conflict
                }
            } else { saved = nil; after = [] }
        } catch {
            if pendingMutation?.review.id == reviewID {
                pendingMutation = nil
                pendingEnforcesProtectedPaths = true
            }
            let reason: String
            if let failure = error as? NativeAgentProtectedPathFailure {
                reason = failure.localizedDescription
            } else if let error = error as? NativeProjectCheckpointStore.Failure {
                reason = error.localizedDescription
            } else if error as? NativeProjectCheckpointFiles.Failure == .tooLarge {
                reason = "A file exceeds the 4 MiB checkpoint limit."
            } else {
                reason = "The project changed or its checkpoint could not be saved."
            }
            return .init(toolResult: .init(success: false, output: reason + " No file was written."), disposition: .noCommit)
        }
        pendingMutation = nil
        pendingEnforcesProtectedPaths = true
        let pathPolicy = protectedPaths
        let checkpoint = mutationCheckpoint
        let projectRoot = root.url
        let result = root.commitMutation(pending, authorization: authorization) { boundary in
            try checkpoint(boundary)
            if enforceProtectedPaths, case .beforeCommit = boundary {
                try Self.validateProjectMutationPaths(path: pending.review.path, destination: pending.review.destination,
                                                      root: projectRoot, policy: pathPolicy)
            }
        }
        if let checkpointStore, let saved, result.toolResult.success {
            do {
                var observed: [NativeProjectCheckpointFile] = []
                if case .verified(let receipt) = result.disposition, let path = after.first?.path {
                    let actual = try captureCheckpointFile(path, root: root, expectedIdentity: receipt.committedIdentity)
                    guard actual.data == receipt.committedBytes, actual.mode == receipt.committedMode,
                          actual.groupID == receipt.committedGroupID else {
                        throw NativeAgentMutationFailure.conflict
                    }
                    observed = [actual]
                } else if pending.review.operation == .moveFile {
                    observed = try after.map {
                        try captureCheckpointFile($0.path, root: root,
                            expectedIdentity: $0.data == nil ? nil : pending.review.sourceIdentity)
                    }
                    guard observed == after else { throw NativeAgentMutationFailure.conflict }
                } else { throw NativeAgentMutationFailure.unavailable }
                _ = try await checkpointStore.markVerified(id: saved.id, project: saved.project, expectedAfter: observed)
            } catch {
                // A pending preimage stays available for explicit recovery.
                return result
            }
        }
        return result
    }

    private func captureCheckpointFile(_ path: ProjectRelativePath, root: AgentWorkspaceRoot,
                                       expectedIdentity: ProjectFileIdentity? = nil) throws -> NativeProjectCheckpointFile {
        try NativeProjectCheckpointFiles.capture(root: root.descriptor.value, expectedRoot: rootIdentity, path: path,
                                                 expectedFileIdentity: expectedIdentity) {
            try root.validate()
        }
    }

    private func checkpointImages(for pending: NativeAgentPreparedMutation, root: AgentWorkspaceRoot)
        throws -> (before: [NativeProjectCheckpointFile], after: [NativeProjectCheckpointFile]) {
        let path = try ProjectRelativePath.checkpointPath(pending.review.path)
        let current = try captureCheckpointFile(path, root: root, expectedIdentity: pending.review.sourceIdentity)
        guard current.data == pending.review.oldText.map({ Data($0.utf8) }),
              current.mode == pending.originalIdentity.map({ UInt16($0.mode & 0o777) }),
              current.groupID == pending.originalIdentity?.group else {
            throw NativeAgentMutationFailure.conflict
        }
        if let destination = pending.review.destination {
            let target = try ProjectRelativePath.checkpointPath(destination)
            let absent = try captureCheckpointFile(target, root: root)
            guard absent.data == nil else { throw NativeAgentMutationFailure.conflict }
            return ([current, absent], [.init(path: path, data: nil, mode: nil),
                .init(path: target, data: current.data, mode: current.mode,
                      groupID: current.groupID, provenance: pending.provenance)])
        }
        return ([current], [.init(path: path, data: Data(pending.review.newText.utf8), mode: current.mode ?? 0o600)])
    }

    func execute(_ call: NativeWorkspaceToolCall, allowOutsidePaths: Bool = false) async -> NativeWorkspaceToolResult {
        do {
            try Task.checkCancellation()
            guard let root else { throw AgentWorkspaceFailure.revoked }
            guard call.grantID == grantID, NativeWorkspaceToolLimits.validID(call.callID) else {
                throw AgentWorkspaceFailure.invalidGrant
            }
            guard Self.advertisedToolNames.contains(call.toolName) else {
                throw AgentWorkspaceFailure.unsupportedTool
            }
            guard !call.arguments.path.split(separator: "/").contains(where: { AgentWorkspaceRoot.isRecoveryName($0) }) else { throw AgentWorkspaceFailure.invalidPath }
            try call.arguments.validate(tool: call.toolName, allowAbsolutePaths: allowOutsidePaths)
            if allowOutsidePaths, NativeAgentOutsideWorkspace.handlesCall(call) {
                let output = try NativeAgentOutsideWorkspace.execute(call, root: root, protectedPaths: protectedPaths.recoveryOnly)
                try Task.checkCancellation()
                return .init(success: true, output: output)
            }
            try root.validate()
            let output: String
            switch call.toolName {
            case "readFile": output = try root.readJSON(path: call.arguments.path)
            case "readFileRange":
                guard let start = call.arguments.startLine, let count = call.arguments.maxLines else { throw AgentWorkspaceFailure.invalidRange }
                output = try root.readRangeJSON(path: call.arguments.path, startLine: start, maxLines: count)
            case "listDirectory": output = try root.listJSON(path: call.arguments.path)
            case "searchFiles": output = try root.searchJSON(path: call.arguments.path, query: call.arguments.query!)
            default: throw AgentWorkspaceFailure.unsupportedTool
            }
            try root.validate()
            try Task.checkCancellation()
            return .init(success: true, output: output)
        } catch is CancellationError {
            return .init(success: false, output: "The workspace operation was cancelled.")
        } catch is NativeAgentProtectedPathFailure {
            return .init(success: false, output: NativeAgentOutsideWorkspace.protectedRefusalMessage)
        } catch let error as AgentWorkspaceFailure {
            return .init(success: false, output: error.message)
        } catch {
            return .init(success: false, output: "The workspace request is invalid or the selected item is unavailable.")
        }
    }
}

enum AgentWorkspaceFailure: Error {
    case revoked, invalidGrant, unsupportedTool, invalidPath, unavailable, changed, tooLarge, notText, enumerationLimit, invalidRange, rangeLineTooLarge
    var message: String {
        switch self {
        case .revoked: "Agent access has been revoked. Select the folder again to grant access."
        case .invalidGrant: "This request does not belong to the current agent access grant."
        case .unsupportedTool: "This workspace tool is not enabled. Available read tools: listDirectory, readFile, readFileRange, searchFiles."
        case .invalidPath: "Use a relative path inside the selected folder. Symbolic links and mounted volumes are not followed."
        case .unavailable: "The selected file or directory cannot be accessed. Special files and symbolic links are not read."
        case .changed: "The file or folder changed during access. No content was returned; retry the operation."
        case .tooLarge: "The complete file exceeds the 262144-byte file limit or the encoded result exceeds the 2097152-byte result limit. No partial file content was returned."
        case .invalidRange: "Use startLine from 1 through the file's line count and maxLines from 1 through 200. An empty file can be read at startLine 1."
        case .rangeLineTooLarge: "The first requested line exceeds the 16384-byte range-text limit. Read the complete file instead; no partial line was returned."
        case .notText: "The file is not valid UTF-8 text or contains binary data."
        case .enumerationLimit: "The directory exceeds the 4096-entry scan limit. Select a smaller subdirectory."
        }
    }
}

final class AgentWorkspaceDescriptor {
    let value: Int32
    private var closed = false
    init(_ value: Int32) throws {
        guard value >= 0 else { throw AgentWorkspaceFailure.unavailable }
        self.value = value
    }
    func close() { if !closed { closed = true; Darwin.close(value) } }
    deinit { close() }
    func metadata() throws -> AgentWorkspaceMetadata {
        var value = stat()
        guard Darwin.fstat(self.value, &value) == 0 else { throw AgentWorkspaceFailure.unavailable }
        return AgentWorkspaceMetadata(value)
    }
}

struct AgentWorkspaceMetadata: Equatable {
    let device: dev_t
    let inode: ino_t
    let generation: UInt32
    let birthSeconds: Int
    let birthNanos: Int
    let mode: mode_t
    let size: off_t
    let links: nlink_t
    let owner: uid_t
    let group: gid_t
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int
    init(_ value: stat) {
        device = value.st_dev; inode = value.st_ino; mode = value.st_mode
        generation = value.st_gen; birthSeconds = value.st_birthtimespec.tv_sec; birthNanos = value.st_birthtimespec.tv_nsec
        size = value.st_size; links = value.st_nlink
        owner = value.st_uid; group = value.st_gid
        modifiedSeconds = value.st_mtimespec.tv_sec; modifiedNanos = value.st_mtimespec.tv_nsec
        changedSeconds = value.st_ctimespec.tv_sec; changedNanos = value.st_ctimespec.tv_nsec
    }
    var kind: String {
        switch mode & S_IFMT {
        case S_IFDIR: "directory"
        case S_IFREG: "file"
        case S_IFLNK: "symbolicLink"
        default: "special"
        }
    }
    func sameIdentity(as other: Self) -> Bool {
        device == other.device && inode == other.inode && mode & S_IFMT == other.mode & S_IFMT && links > 0
    }
}

struct AgentWorkspaceEntry: Encodable {
    let name: String
    let path: String
    let kind: String
}

/// All relative traversal uses pinned parent descriptors and O_NOFOLLOW. The
/// absolute grant path is walked the same way, never via realpath + open.
final class AgentWorkspaceRoot {
    let url: URL
    let scopeStarted: Bool
    let descriptor: AgentWorkspaceDescriptor
    let identity: AgentWorkspaceMetadata
    private let recoveryProtection: NativeAgentProtectedPaths?
    let recoveryLocation: NativeAgentRecoveryLocation
    static func isRecoveryName(_ name: some StringProtocol) -> Bool {
        let normalized = name.lowercased()
        return normalized.hasPrefix(".fusion-agent-recovery-") || normalized.hasPrefix(".fusion-checkpoint-recovery-")
            || normalized.hasPrefix(".fusion-source-save-v1-")
    }
    static let resultLimit = 50
    static let directoryScanLimit = 4096

    init(url: URL, recoveryProtection: NativeAgentProtectedPaths? = nil,
         recoveryLocation: NativeAgentRecoveryLocation = .project) throws {
        self.recoveryLocation = recoveryLocation
        self.recoveryProtection = recoveryProtection
        guard url.isFileURL, url.path != "/", url.path.hasPrefix("/") else {
            throw AgentWorkspaceFailure.invalidPath
        }
        self.url = url
        scopeStarted = url.startAccessingSecurityScopedResource()
        do {
            descriptor = try Self.openAbsoluteDirectory(url.path)
            identity = try descriptor.metadata()
        } catch {
            if scopeStarted { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    deinit {
        descriptor.close()
        // Scope outlives all descriptors and every synchronous operation.
        if scopeStarted { url.stopAccessingSecurityScopedResource() }
    }

    static func openAbsoluteDirectory(_ path: String) throws -> AgentWorkspaceDescriptor {
        var current = try AgentWorkspaceDescriptor(Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW))
        for component in path.split(separator: "/") {
            guard component != ".", component != "..", !component.contains("\0") else { throw AgentWorkspaceFailure.invalidPath }
            let next = try withExtendedLifetime(current) {
                try AgentWorkspaceDescriptor(Darwin.openat(current.value, String(component), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW))
            }
            current = next
        }
        return current
    }

    func validate() throws {
        try Task.checkCancellation()
        try validateIdentity()
    }

    func validateIdentity() throws {
        let current = try Self.openAbsoluteDirectory(url.path)
        guard try current.metadata().sameIdentity(as: identity),
              try descriptor.metadata().sameIdentity(as: identity) else { throw AgentWorkspaceFailure.changed }
    }

    func open(path: String, directory: Bool) throws -> (AgentWorkspaceDescriptor, [AgentWorkspaceMetadata]) {
        guard NativeWorkspaceToolLimits.validPath(path, allowRoot: directory) else { throw AgentWorkspaceFailure.invalidPath }
        try validate()
        var current = try AgentWorkspaceDescriptor(Darwin.openat(descriptor.value, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW))
        var chain = [try current.metadata()]
        let components = path == "." ? [] : path.split(separator: "/").map(String.init)
        for (index, name) in components.enumerated() {
            try Task.checkCancellation()
            var linked = stat()
            guard Darwin.fstatat(current.value, name, &linked, AT_SYMLINK_NOFOLLOW) == 0 else { throw AgentWorkspaceFailure.unavailable }
            let before = AgentWorkspaceMetadata(linked)
            let isDirectory = index < components.count - 1 || directory
            guard before.device == identity.device,
                  before.kind == (isDirectory ? "directory" : "file") else { throw AgentWorkspaceFailure.invalidPath }
            let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (isDirectory ? O_DIRECTORY : 0)
            let next = try withExtendedLifetime(current) {
                try AgentWorkspaceDescriptor(Darwin.openat(current.value, name, flags))
            }
            current = next
            let actual = try current.metadata()
            guard actual.sameIdentity(as: before) else { throw AgentWorkspaceFailure.changed }
            chain.append(actual)
        }
        try recoveryProtection?.validateUnprotectedPath(url.appendingPathComponent(path), openedDescriptor: current.value)
        return (current, chain)
    }

    func verify(path: String, directory: Bool, chain: [AgentWorkspaceMetadata]) throws {
        let (_, after) = try open(path: path, directory: directory)
        guard after.count == chain.count, zip(after, chain).allSatisfy({ $0.sameIdentity(as: $1) }) else {
            throw AgentWorkspaceFailure.changed
        }
    }

    func read(path: String, maximumBytes: Int = NativeWorkspaceToolLimits.maximumTextBytes) throws -> (text: String, bytes: Data) {
        let (file, chain) = try open(path: path, directory: false)
        let before = try file.metadata()
        guard before.kind == "file", before.size >= 0 else { throw AgentWorkspaceFailure.unavailable }
        guard before.size <= maximumBytes else { throw AgentWorkspaceFailure.tooLarge }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(file.value, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw AgentWorkspaceFailure.unavailable
            }
            if count == 0 { break }
            guard data.count + count <= maximumBytes else { throw AgentWorkspaceFailure.tooLarge }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard try file.metadata() == before, data.count == before.size else { throw AgentWorkspaceFailure.changed }
        try verify(path: path, directory: false, chain: chain)
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { throw AgentWorkspaceFailure.notText }
        return (text, data)
    }

    func readJSON(path: String) throws -> String {
        let value = try read(path: path)
        struct Result: Encodable { let path: String; let text: String; let byteCount: Int; let sha256: String }
        return try encode(Result(path: path, text: value.text, byteCount: value.bytes.count,
            sha256: SHA256.hash(data: value.bytes).map { String(format: "%02x", $0) }.joined()))
    }

    func entries(path: String, includeRecovery: Bool = false, scanLimit: Int = AgentWorkspaceRoot.directoryScanLimit)
        throws -> [AgentWorkspaceEntry] {
        guard (0...40_000).contains(scanLimit) else { throw AgentWorkspaceFailure.enumerationLimit }
        let (directory, chain) = try open(path: path, directory: true)
        let before = try directory.metadata()
        let streamDescriptor = Darwin.openat(directory.value, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard streamDescriptor >= 0 else { throw AgentWorkspaceFailure.unavailable }
        guard let stream = Darwin.fdopendir(streamDescriptor) else {
            Darwin.close(streamDescriptor); throw AgentWorkspaceFailure.unavailable
        }
        defer { Darwin.closedir(stream) }
        var result = [AgentWorkspaceEntry]()
        var scanned = 0
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let item = Darwin.readdir(stream) else {
                guard errno == 0 else { throw AgentWorkspaceFailure.unavailable }
                break
            }
            let nameLength = Int(item.pointee.d_namlen)
            let name = withUnsafeBytes(of: item.pointee.d_name) { String(bytes: $0.prefix(nameLength), encoding: .utf8) }
            guard let name else { throw AgentWorkspaceFailure.notText }
            if name == "." || name == ".." { continue }
            scanned += 1
            guard scanned <= scanLimit else { throw AgentWorkspaceFailure.enumerationLimit }
            if !includeRecovery && Self.isRecoveryName(name) { continue }
            let relative = path == "." ? name : path + "/" + name
            var linked = stat()
            guard Darwin.fstatat(directory.value, name, &linked, AT_SYMLINK_NOFOLLOW) == 0 else { throw AgentWorkspaceFailure.changed }
            let metadata = AgentWorkspaceMetadata(linked)
            result.append(.init(name: name, path: relative,
                kind: metadata.device == identity.device ? metadata.kind : "mount"))
        }
        guard try directory.metadata() == before else { throw AgentWorkspaceFailure.changed }
        try verify(path: path, directory: true, chain: chain)
        return result.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
    }

    func listJSON(path: String) throws -> String {
        let all = try entries(path: path)
        struct Result: Encodable { let path: String; let entries: [AgentWorkspaceEntry]; let hasMore: Bool; let limit: Int; let totalEntries: Int }
        var selected = Array(all.prefix(Self.resultLimit))
        while true {
            do { return try encode(Result(path: path, entries: selected, hasMore: selected.count < all.count, limit: Self.resultLimit, totalEntries: all.count)) }
            catch AgentWorkspaceFailure.tooLarge {
                guard !selected.isEmpty else { throw AgentWorkspaceFailure.tooLarge }
                selected.removeLast()
            }
        }
    }

    func searchJSON(path: String, query: String) throws -> String {
        struct Result: Encodable {
            let entries: [AgentWorkspaceEntry]
            let hasMore: Bool
            let limit: Int
            let scannedEntries: Int
            let skippedLargeFiles: Int
            let skippedBinaryFiles: Int
            let skippedLinksAndSpecialFiles: Int
            let scanLimitReached: Bool
            let contentBytesRead: Int
            let matching: String
        }
        var pending: [(String, Int)] = [(path, 0)]
        var matches = [AgentWorkspaceEntry]()
        var scanned = 0, large = 0, binary = 0, special = 0, bytesRead = 0
        var limited = false
        search: while let (directory, depth) = pending.popLast() {
            try Task.checkCancellation()
            guard depth < 32 else { limited = true; continue }
            let values = try entries(path: directory)
            var children = [(String, Int)]()
            for entry in values {
                try Task.checkCancellation()
                guard scanned < 2048, bytesRead < 1_048_576 else { limited = true; break search }
                scanned += 1
                var matched = entry.path.localizedCaseInsensitiveContains(query)
                if entry.kind == "directory" { children.append((entry.path, depth + 1)) }
                if entry.kind == "file" && !matched {
                    do {
                        let value = try read(path: entry.path, maximumBytes: NativeWorkspaceToolLimits.maximumFragmentBytes)
                        bytesRead += value.bytes.count
                        matched = value.text.localizedCaseInsensitiveContains(query)
                    } catch AgentWorkspaceFailure.tooLarge { large += 1 }
                    catch AgentWorkspaceFailure.notText { binary += 1 }
                } else if entry.kind != "file" && entry.kind != "directory" { special += 1 }
                if matched {
                    matches.append(entry)
                    if matches.count > Self.resultLimit { limited = true; break search }
                }
            }
            pending.append(contentsOf: children.reversed())
        }
        var selected = Array(matches.prefix(Self.resultLimit))
        while true {
            do {
                return try encode(Result(entries: selected, hasMore: limited || selected.count < matches.count,
                    limit: Self.resultLimit, scannedEntries: scanned, skippedLargeFiles: large,
                    skippedBinaryFiles: binary, skippedLinksAndSpecialFiles: special,
                    scanLimitReached: limited, contentBytesRead: bytesRead,
                    matching: "Case-insensitive literal match in relative paths or complete UTF-8 file contents; symbolic links are not followed."))
            } catch AgentWorkspaceFailure.tooLarge {
                guard !selected.isEmpty else { throw AgentWorkspaceFailure.tooLarge }
                selected.removeLast()
            }
        }
    }

    func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(value)
        guard bytes.count <= NativeWorkspaceToolLimits.maximumResultBytes else { throw AgentWorkspaceFailure.tooLarge }
        return String(decoding: bytes, as: UTF8.self)
    }
}
