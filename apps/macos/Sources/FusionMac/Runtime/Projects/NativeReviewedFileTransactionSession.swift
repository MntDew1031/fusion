import Darwin
import Foundation
import FusionCore

/// Review supplies inert bytes; the selected folder and root identity supply authority.
actor NativeReviewedFileTransactionSession {
    enum Operation: Sendable { case modify, create, delete }
    struct Change: Sendable {
        let path: ProjectRelativePath
        let operation: Operation
        let expected: Data?
        let replacement: Data?
    }
    enum Failure: Error, Equatable, LocalizedError {
        case invalidChanges, stale([ProjectRelativePath]), busy, recoveryRequired(UUID), noLongerUndoable
        var errorDescription: String? {
            switch self {
            case .invalidChanges: "The review must explicitly describe each file creation, modification or deletion."
            case .stale(let paths): "Files changed: \(paths.map(\.checkpointDisplayPath).joined(separator: ", ")). Review again before applying."
            case .noLongerUndoable: "No longer undoable"
            case .busy: "Another reviewed file operation is still settling for this project."
            case .recoveryRequired: "The bundle journal was preserved. Reopen this project to finish recovery before applying again."
            }
        }
    }
    enum Boundary: Sendable { case staged, beforePublish(Int), published(Int), verified }

    nonisolated let key: NativeProjectCheckpointStore.ProjectKey
    nonisolated let fence: NativeWorkspacePublicationFence
    private let root: AgentWorkspaceRoot
    private let store: NativeProjectCheckpointStore
    private var uncertainBundleID: UUID?
    private let boundary: @Sendable (Boundary) throws -> Void

    init(url: URL, selection: ProjectSelectionContext, store: NativeProjectCheckpointStore,
         boundary: @escaping @Sendable (Boundary) throws -> Void = { _ in }) throws {
        try NativeAgentProtectedPaths.fusionPrivateStorage.validateGrantRoot(url)
        let opened = try AgentWorkspaceRoot(url: url)
        try NativeAgentProtectedPaths.fusionPrivateStorage.validateGrantRoot(url, openedRootDescriptor: opened.descriptor.value)
        var metadata = stat()
        guard fstat(opened.descriptor.value, &metadata) == 0,
              try ProjectDescriptorIdentity(metadata: metadata).fileIdentity == selection.rootIdentity else {
            throw ProjectAccessError.staleSelection
        }
        root = opened; self.store = store; self.boundary = boundary
        key = .init(profileID: selection.profileID, rootIdentity: selection.rootIdentity)
        fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
    }

    func capture(path: ProjectRelativePath) throws -> NativeProjectCheckpointFile {
        try check()
        let image = try NativeProjectCheckpointFiles.capture(root: root.descriptor.value,
            expectedRoot: key.rootIdentity, path: path, check: check)
        guard !image.isDirectory else { throw Failure.invalidChanges }
        return image
    }

    @discardableResult
    func apply(changes: [Change], chatID: String? = nil, turnID: String? = nil) async throws -> UUID {
        try NativeReviewedFileTransactionRegistry.shared.acquire(key.rootIdentity)
        defer { NativeReviewedFileTransactionRegistry.shared.release(key.rootIdentity) }
        let lease = try await store.acquireReviewedBundleLease()
        defer { lease.release() }
        _ = try await recover()
        guard !changes.isEmpty, changes.count <= NativeProjectCheckpointStore.maximumFileCount,
              Set(changes.map(\.path)).count == changes.count else { throw Failure.invalidChanges }
        for change in changes {
            switch (change.operation, change.expected, change.replacement) {
            case (.modify, .some, .some), (.create, .none, .some), (.delete, .some, .none): break
            default: throw Failure.invalidChanges
            }
        }
        let before = try changes.map { try capture(path: $0.path) }
        let stale = zip(changes, before).filter { $0.expected != $1.data }.map { $0.0.path }
        guard stale.isEmpty else { throw Failure.stale(stale) }
        let after = zip(changes, before).map { change, old in
            NativeProjectCheckpointFile(path: change.path, data: change.replacement,
                mode: change.replacement == nil ? nil : old.mode ?? 0o644,
                groupID: change.replacement == nil ? nil : old.groupID ?? UInt32(getegid()),
                provenance: change.replacement == nil ? nil : old.provenance)
        }
        return try await perform(before: before, after: after, chatID: chatID, turnID: turnID)
    }

    @discardableResult
    func undo(checkpointID: UUID) async throws -> UUID {
        try NativeReviewedFileTransactionRegistry.shared.acquire(key.rootIdentity)
        defer { NativeReviewedFileTransactionRegistry.shared.release(key.rootIdentity) }
        let lease = try await store.acquireReviewedBundleLease()
        defer { lease.release() }
        _ = try await recover()
        let saved: NativeProjectCheckpointStore.Checkpoint
        do { saved = try await store.load(id: checkpointID, project: key) }
        catch NativeProjectCheckpointStore.Failure.missing { throw Failure.noLongerUndoable }
        guard saved.isReviewedBundle, saved.isVerified else { throw Failure.invalidChanges }
        let before = try saved.files.map { try capture(path: $0.before.path) }
        let stale = zip(saved.files, before).filter { $0.expectedAfter != $1 }.map { $0.1.path }
        guard stale.isEmpty else { throw Failure.stale(stale) }
        return try await perform(before: before, after: saved.files.map(\.before), chatID: saved.chatID, turnID: saved.turnID)
    }

    /// Call after reopening the selected project, before enabling new writes.
    /// A journal never recreates a folder grant from a serialized path.
    @discardableResult
    func recoverPending() async throws -> [UUID] {
        try NativeReviewedFileTransactionRegistry.shared.acquire(key.rootIdentity)
        defer { NativeReviewedFileTransactionRegistry.shared.release(key.rootIdentity) }
        let lease = try await store.acquireReviewedBundleLease()
        defer { lease.release() }
        uncertainBundleID = nil
        return try await recover()
    }

    private func recover() async throws -> [UUID] {
        try check()
        var restored: [UUID] = []
        for saved in try await store.reviewedBundles(project: key) {
            do {
                let bundle = try makeBundle(saved)
                if saved.isVerified {
                    try bundle.cleanup()
                    try await store.markReviewedBundleClean(id: saved.id, project: key)
                }
                else {
                    try bundle.rollback()
                    try await store.retireRolledBackReviewedBundle(id: saved.id, project: key)
                    restored.append(saved.id)
                }
            } catch {
                uncertainBundleID = saved.id
                throw Failure.recoveryRequired(saved.id)
            }
        }
        try check()
        return restored
    }

    private func perform(before: [NativeProjectCheckpointFile], after: [NativeProjectCheckpointFile],
                         chatID: String?, turnID: String?) async throws -> UUID {
        try check()
        let saved = try await store.create(project: key, files: before, plannedAfter: after,
                                            chatID: chatID, turnID: turnID, reviewedBundle: true)
        let bundle = try makeBundle(saved)
        var publicationAttempted = false
        do {
            try check()
            try bundle.stage()
            try boundary(.staged)
            // All selected bases are checked again after every stage is durable.
            try bundle.validateBefore()
            try await store.markReviewedBundlePublicationStarted(id: saved.id, project: key, stagedAfter: bundle.after)
            for index in before.indices {
                try check()
                try boundary(.beforePublish(index))
                try bundle.validateParents()
                publicationAttempted = true
                try bundle.publish(index) { operation in
                    try fence.performAuthorized(grantID: fence.grantID, operation: operation)
                }
                try boundary(.published(index))
                try bundle.validateParents()
            }
            try bundle.validatePublished()
        } catch {
            do {
                try bundle.validateParents()
                if publicationAttempted { try bundle.rollback() }
                else { try bundle.cleanup() }
                try await store.retireRolledBackReviewedBundle(id: saved.id, project: key)
            } catch {
                uncertainBundleID = saved.id
                throw Failure.recoveryRequired(saved.id)
            }
            throw error
        }
        // A failed durability acknowledgement has an unknown commit result. Keep
        // the journal; recovery decides from its persisted state, never guesses.
        do { _ = try await store.markVerified(id: saved.id, project: key, expectedAfter: bundle.after) }
        catch {
            uncertainBundleID = saved.id
            throw Failure.recoveryRequired(saved.id)
        }
        do {
            try boundary(.verified)
            try bundle.cleanup()
            try await store.markReviewedBundleClean(id: saved.id, project: key)
        } catch {
            uncertainBundleID = saved.id
            throw Failure.recoveryRequired(saved.id)
        }
        return saved.id
    }

    private func makeBundle(_ saved: NativeProjectCheckpointStore.Checkpoint) throws -> NativeProjectCheckpointFiles.ReviewedBundle {
        try NativeProjectCheckpointFiles.ReviewedBundle(id: saved.id, root: root.descriptor.value,
            expectedRoot: key.rootIdentity, before: saved.files.map(\.before), after: saved.files.map(\.plannedAfter),
            publicationStarted: saved.bundlePublicationStarted, check: root.validateIdentity)
    }

    private func check() throws {
        if let uncertainBundleID { throw Failure.recoveryRequired(uncertainBundleID) }
        try Task.checkCancellation()
        guard fence.authorize(grantID: fence.grantID) else { throw ProjectAccessError.staleSelection }
        try root.validateIdentity()
    }
}

private final class NativeReviewedFileTransactionRegistry: @unchecked Sendable {
    static let shared = NativeReviewedFileTransactionRegistry()
    private let lock = NSLock()
    private var active: Set<ProjectFileIdentity> = []
    func acquire(_ root: ProjectFileIdentity) throws {
        lock.lock(); defer { lock.unlock() }
        guard active.insert(root).inserted else { throw NativeReviewedFileTransactionSession.Failure.busy }
    }
    func release(_ root: ProjectFileIdentity) {
        lock.lock(); defer { lock.unlock() }
        active.remove(root)
    }
}
