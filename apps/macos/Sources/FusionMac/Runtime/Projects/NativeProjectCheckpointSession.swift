import AppKit
import Darwin
import Foundation
import FusionCore

/// One user-picked folder, matched against the currently selected project.
/// The folder capability is never serialized with the checkpoints.
actor NativeProjectCheckpointSession {
    enum FileAction: Sendable {
        case create(path: ProjectRelativePath, directory: Bool)
        case rename(path: ProjectRelativePath, identity: ProjectFileIdentity, destination: ProjectRelativePath)
        case trash(path: ProjectRelativePath, identity: ProjectFileIdentity)
        case importCopy(source: URL, destination: ProjectRelativePath)
        case exportCopy(path: ProjectRelativePath, identity: ProjectFileIdentity, directory: URL)
    }

    struct FilePlan: Sendable {
        let summary: String
        let needsConfirmation: Bool
        let changesProject: Bool
        fileprivate let grantID: String
        fileprivate let action: FileAction
        fileprivate let before: [NativeProjectCheckpointFile]
        fileprivate let after: [NativeProjectCheckpointFile]
        fileprivate let parents: [ProjectRelativePath: ProjectFileIdentity]
        fileprivate let externalSource: ImportSnapshot?
        fileprivate let exportDestination: ProjectFileIdentity?
    }

    fileprivate struct ImportSnapshot: Sendable, Equatable {
        let image: NativeProjectCheckpointFile
        let folder: ProjectFileIdentity
        let entry: ProjectFileIdentity
    }

    enum FileActionFailure: Error, LocalizedError, Equatable {
        case confirmationRequired, outsideProjectRequired, destinationExists, sourceChanged
        case trashUnavailable, unfinishedCheckpoint, projectChanged
        case trashRecoveryPreserved(String)

        var errorDescription: String? {
            switch self {
            case .confirmationRequired: "Review and confirm this action first."
            case .outsideProjectRequired: "Choose a file or folder outside the current project."
            case .destinationExists: "An item already has that name. Fusion kept it unchanged."
            case .sourceChanged: "The reviewed item disappeared or changed. Choose it again."
            case .trashUnavailable: "The macOS Trash for this project volume is unavailable. The item was kept."
            case .trashRecoveryPreserved(let path):
                "Trash could not be confirmed. The item may still be at \(path). Review the saved checkpoint before retrying."
            case .unfinishedCheckpoint: "The file action may have finished. Refresh the project and review the saved checkpoint before retrying."
            case .projectChanged: "The project or its folder changed. Reopen it before trying again."
            }
        }
    }

    struct Preview: Identifiable, Sendable {
        let before: NativeProjectCheckpointFile
        let current: NativeProjectCheckpointFile
        let conflict: Bool
        var id: ProjectRelativePath { before.path }
    }

    private let root: AgentWorkspaceRoot
    private let store: NativeProjectCheckpointStore
    private let selection: ProjectSelectionContext
    private let recycle: @MainActor @Sendable (URL) async -> Bool
    nonisolated let key: NativeProjectCheckpointStore.ProjectKey
    nonisolated let fence: NativeWorkspacePublicationFence

    init(url: URL, selection: ProjectSelectionContext, store: NativeProjectCheckpointStore,
         recycle: @escaping @MainActor @Sendable (URL) async -> Bool = { url in
             await withCheckedContinuation { completion in
                 NSWorkspace.shared.recycle([url]) { moved, _ in
                     completion.resume(returning: moved[url] != nil)
                 }
             }
         }) throws {
        try NativeAgentProtectedPaths.fusionPrivateStorage.validateGrantRoot(url)
        let root = try AgentWorkspaceRoot(url: url)
        try NativeAgentProtectedPaths.fusionPrivateStorage.validateGrantRoot(url, openedRootDescriptor: root.descriptor.value)
        var metadata = stat()
        guard fstat(root.descriptor.value, &metadata) == 0,
              try ProjectDescriptorIdentity(metadata: metadata).fileIdentity == selection.rootIdentity else {
            throw ProjectAccessError.staleSelection
        }
        self.root = root
        self.store = store
        self.selection = selection
        self.recycle = recycle
        key = .init(profileID: selection.profileID, rootIdentity: selection.rootIdentity)
        fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
    }

    func list() async throws -> [NativeProjectCheckpointStore.Summary] {
        try check()
        let entries = try await store.list(project: key)
        try check()
        return entries
    }

    /// An exact saved preimage can restore an absent name, including after a crash before verification.
    /// Do not create a second checkpoint. The saved preimage may occupy the last slot.
    func undoDeletion(id: UUID, chatID: String, turnID: String, callID: String) async throws {
        try check()
        guard let saved = try await store.lookupDeletion(project: key, chatID: chatID,
                                                         turnID: turnID, callID: callID),
              saved.id == id, saved.project == key, saved.files.count == 1,
              let entry = saved.files.first, entry.before.data != nil else {
            throw NativeProjectCheckpointStore.Failure.missing
        }
        let absent = entry.expectedAfter ?? entry.plannedAfter
        let path = entry.before.path
        guard absent.data == nil, absent.path == path else { throw NativeProjectCheckpointStore.Failure.corrupt }
        let relative = path.components.map { String(decoding: $0.bytes, as: UTF8.self) }.joined(separator: "/")
        guard NativeWorkspaceToolLimits.validPath(relative),
              try ProjectRelativePath.checkpointPath(relative) == path else {
            throw NativeProjectCheckpointFiles.Failure.reservedPath
        }
        let target = root.url.appendingPathComponent(relative)
        func validateTarget() throws {
            try check()
            try selection.agentLiveness?.validate()
            try NativeAgentProtectedPaths.fusionPrivateStorage.validateRestrictedWrite(target, projectRoot: root.url)
        }
        try validateTarget()
        guard try capture(path) == absent else { throw NativeProjectCheckpointFiles.Failure.changed }
        // Passing the stored absence, never a fresh conflicting image, selects RENAME_EXCL.
        _ = try NativeProjectCheckpointFiles.restore(root: root.descriptor.value, expectedRoot: key.rootIdentity,
            target: entry.before, expectedCurrent: absent, retainNewProvenance: true, check: check) { operation in
                try validateTarget()
                if let live = selection.agentLiveness {
                    return try live.withAdmission {
                        try fence.performAuthorized(grantID: fence.grantID, operation: operation)
                    }
                }
                return try fence.performAuthorized(grantID: fence.grantID, operation: operation)
            }
    }

    func undoReviewedBundle(id: UUID) async throws {
        try check()
        let transaction = try NativeReviewedFileTransactionSession(url: root.url, selection: selection, store: store)
        defer { transaction.fence.revoke() }
        try await transaction.undo(checkpointID: id)
    }

    func capture(paths: [ProjectRelativePath]) async throws {
        let files = try paths.map { try capture($0) }
        let saved = try await store.create(project: key, files: files, plannedAfter: files)
        try check()
        _ = try await store.markVerified(id: saved.id, project: key, expectedAfter: files)
    }

    func preview(id: UUID) async throws -> [Preview] {
        let saved = try await store.load(id: id, project: key)
        return try saved.files.map { entry in
            let current = try capture(entry.before.path)
            return Preview(before: entry.before, current: current, conflict: current != entry.expectedAfter)
        }
    }

    @discardableResult
    func restore(_ entries: [Preview]) async throws -> [ProjectRelativePath] {
        let changes = entries.filter { $0.before != $0.current }
        guard !changes.isEmpty else { return [] }
        for entry in changes {
            guard try capture(entry.id) == entry.current else { throw NativeProjectCheckpointFiles.Failure.changed }
        }
        let undo = try await store.create(project: key, files: changes.map(\.current), plannedAfter: changes.map(\.before))
        var recovery: [ProjectRelativePath] = []
        for entry in changes {
            let restored = try NativeProjectCheckpointFiles.restore(root: root.descriptor.value, expectedRoot: key.rootIdentity,
                target: entry.before, expectedCurrent: entry.current, check: check) { operation in
                    try fence.performAuthorized(grantID: fence.grantID, operation: operation)
                }
            if let retained = restored.recoveryPath { recovery.append(retained) }
        }
        _ = try await store.markVerified(id: undo.id, project: key, expectedAfter: changes.map(\.before))
        return recovery
    }

    func makeVerification() throws -> NativeProjectVerification {
        try check()
        return NativeProjectVerification(rootURL: root.url, expectedRootIdentity: key.rootIdentity)
    }

    func plan(_ action: FileAction) throws -> FilePlan {
        try check()
        let before: [NativeProjectCheckpointFile], after: [NativeProjectCheckpointFile]
        let summary: String
        var externalSource: ImportSnapshot?
        var exportDestination: ProjectFileIdentity?
        var needsConfirmation = true, changesProject = true
        switch action {
        case .create(let path, let directory):
            before = [try requireMissing(path)]
            after = [.init(path: path, data: directory ? try NativeProjectCheckpointTree.empty() : Data(),
                           mode: directory ? 0o755 : 0o644, isDirectory: directory)]
            summary = "Create \(path.checkpointDisplayPath)."
            needsConfirmation = false
        case .rename(let path, let identity, let destination):
            let source = try capture(path, identity: identity)
            before = [source, try requireMissing(destination)]
            after = [Self.missing(path), Self.copy(source, to: destination)]
            summary = "Rename \(path.checkpointDisplayPath) to \(destination.checkpointDisplayPath). A checkpoint will retain the original."
        case .trash(let path, let identity):
            before = [try capture(path, identity: identity)]
            after = [Self.missing(path)]
            summary = "Move \(path.checkpointDisplayPath) to the macOS Trash. A checkpoint will retain the original."
        case .importCopy(let source, let destination):
            before = [try requireMissing(destination)]
            let imported = try importSource(source)
            let image = imported.image
            externalSource = imported
            after = [Self.copy(image, to: destination)]
            let size = try image.isDirectory ? NativeProjectCheckpointTree.metrics(image.data!) : (entries: 1, bytes: image.data!.count)
            summary = "Copy \(size.entries) item\(size.entries == 1 ? "" : "s") with \(size.bytes.formatted()) bytes to \(destination.checkpointDisplayPath). The source will be kept."
        case .exportCopy(let path, let identity, let directory):
            before = [try capture(path, identity: identity)]
            after = before
            let folder = try pickedFolder(directory)
            try requireOutsideProject(directory, opened: folder.descriptor.value)
            exportDestination = try Self.fileIdentity(folder)
            summary = "Export \(path.checkpointDisplayPath) as a new copy in the chosen folder."
            needsConfirmation = false
            changesProject = false
        }
        let parents = try Dictionary(uniqueKeysWithValues: before.map { ($0.path, try parentIdentity($0.path)) })
        return FilePlan(summary: summary, needsConfirmation: needsConfirmation, changesProject: changesProject,
                        grantID: fence.grantID, action: action, before: before, after: after,
                        parents: parents, externalSource: externalSource, exportDestination: exportDestination)
    }

    func apply(_ plan: FilePlan, confirmed: Bool) async throws {
        guard plan.grantID == fence.grantID else { throw FileActionFailure.projectChanged }
        guard !plan.needsConfirmation || confirmed else { throw FileActionFailure.confirmationRequired }
        try validate(plan)
        let saved = try await store.create(project: key, files: plan.before, plannedAfter: plan.after)
        try validate(plan)
        var expected = plan.after

        switch plan.action {
        case .create(let path, let directory):
            let created = NativeProjectCheckpointFile(path: path, data: plan.after[0].data, mode: plan.after[0].mode,
                                                      groupID: getegid(), isDirectory: directory)
            expected = [try restoreOne(created, current: plan.before[0], retainNewProvenance: true)]
        case .importCopy(let source, _):
            guard try importSource(source) == plan.externalSource else { throw FileActionFailure.sourceChanged }
            try restoreOne(plan.after[0], current: plan.before[0])
        case .rename(let path, _, let destination):
            try publishMove(path, to: root, destination, plan: plan)
        case .trash(let path, let identity):
            try await moveToTrash(path, identity: identity, plan: plan, checkpoint: saved.id)
        case .exportCopy(let path, _, let directory):
            let destination = try pickedFolder(directory)
            try requireOutsideProject(directory, opened: destination.descriptor.value)
            let target = try ProjectRelativePath.root.appending(path.components.last!)
            let identity = try Self.fileIdentity(destination)
            guard identity == plan.exportDestination else { throw FileActionFailure.sourceChanged }
            let current = try NativeProjectCheckpointFiles.capture(root: destination.descriptor.value, expectedRoot: identity,
                                                                    path: target, check: destination.validate)
            guard current.data == nil else { throw FileActionFailure.destinationExists }
            _ = try NativeProjectCheckpointFiles.restore(root: destination.descriptor.value, expectedRoot: identity,
                target: Self.copy(plan.before[0], to: target), expectedCurrent: current, check: {
                    try check(); try destination.validate()
                    try requireOutsideProject(directory, opened: destination.descriptor.value)
                }) { operation in
                    try fence.performAuthorized(grantID: fence.grantID, operation: operation)
                }
        }

        do {
            let observed = try plan.after.map { try capture($0.path) }
            guard observed == expected else { throw FileActionFailure.unfinishedCheckpoint }
            _ = try await store.markVerified(id: saved.id, project: key, expectedAfter: observed)
        } catch {
            throw FileActionFailure.unfinishedCheckpoint
        }
    }

    private func validate(_ plan: FilePlan) throws {
        for entry in plan.before {
            guard try parentIdentity(entry.path) == plan.parents[entry.path] else { throw FileActionFailure.projectChanged }
            let expectedID: ProjectFileIdentity?
            switch plan.action {
            case .rename(let source, let identity, _) where source == entry.path: expectedID = identity
            case .trash(_, let identity), .exportCopy(_, let identity, _): expectedID = identity
            default: expectedID = nil
            }
            guard try capture(entry.path, identity: expectedID) == entry else { throw FileActionFailure.sourceChanged }
        }
    }

    private func parentIdentity(_ path: ProjectRelativePath) throws -> ProjectFileIdentity {
        try NativeProjectCheckpointFiles.parentIdentity(root: root.descriptor.value, expectedRoot: key.rootIdentity,
                                                       path: path, check: check)
    }

    @discardableResult
    private func restoreOne(_ target: NativeProjectCheckpointFile, current: NativeProjectCheckpointFile,
                            retainNewProvenance: Bool = false) throws -> NativeProjectCheckpointFile {
        try NativeProjectCheckpointFiles.restore(root: root.descriptor.value, expectedRoot: key.rootIdentity,
            target: target, expectedCurrent: current, retainNewProvenance: retainNewProvenance, check: check) { operation in
                try fence.performAuthorized(grantID: fence.grantID, operation: operation)
            }.published
    }

    private func publishMove(_ path: ProjectRelativePath, to destination: AgentWorkspaceRoot,
                             _ target: ProjectRelativePath, plan: FilePlan) throws {
        try validate(plan)
        try destination.validate()
        let error: NativeProjectCheckpointFiles.Failure? = try fence.performAuthorized(grantID: fence.grantID) {
            NativeProjectCheckpointFiles.rename(from: root.descriptor.value, path,
                to: destination.descriptor.value, target) == 0 ? nil : NativeProjectCheckpointFiles.systemFailure(otherwise: .changed)
        }
        if let error { throw error }
        do {
            try NativeProjectCheckpointFiles.syncParent(root: root.descriptor.value, expectedRoot: key.rootIdentity,
                                                        path: path, check: check)
            try NativeProjectCheckpointFiles.syncParent(root: destination.descriptor.value,
                expectedRoot: Self.fileIdentity(destination), path: target, check: destination.validate)
        } catch {
            throw FileActionFailure.unfinishedCheckpoint
        }
        if destination !== root {
            let after = try? NativeProjectCheckpointFiles.capture(root: destination.descriptor.value,
                expectedRoot: Self.fileIdentity(destination), path: target, check: destination.validate)
            guard after == Self.copy(plan.before[0], to: target) else { throw FileActionFailure.unfinishedCheckpoint }
        }
    }

    private func moveToTrash(_ path: ProjectRelativePath, identity: ProjectFileIdentity, plan: FilePlan,
                             checkpoint: UUID) async throws {
        // Give Finder a path in private storage, away from replaceable project parents.
        let storage: AgentWorkspaceRoot
        do {
            let url = try await store.prepareTrashStaging()
            storage = try AgentWorkspaceRoot(url: url)
            guard storage.identity.device == root.identity.device else { throw FileActionFailure.trashUnavailable }
        } catch {
            throw FileActionFailure.trashUnavailable
        }
        let folder = checkpoint.uuidString.lowercased()
        guard mkdirat(storage.descriptor.value, folder, 0o700) == 0 else {
            throw NativeProjectCheckpointFiles.systemFailure()
        }
        let stagedURL = storage.url.appendingPathComponent(folder, isDirectory: true)
        let stage = try AgentWorkspaceRoot(url: stagedURL)
        defer {
            if (try? stage.validate()) != nil, (try? storage.validate()) != nil {
                if unlinkat(storage.descriptor.value, folder, AT_REMOVEDIR) == 0 { _ = fsync(storage.descriptor.value) }
            }
        }
        guard fsync(storage.descriptor.value) == 0 else { throw NativeProjectCheckpointFiles.systemFailure() }
        let name = path.components.last!
        let leaf = try ProjectRelativePath.root.appending(name)
        let item = try NativeProjectCheckpointFiles.withName(name.bytes) {
            URL(fileURLWithFileSystemRepresentation: $0, isDirectory: plan.before[0].isDirectory, relativeTo: stagedURL)
        }.absoluteURL
        let stageIdentity = try Self.fileIdentity(stage)
        func stagedIdentity() throws -> ProjectFileIdentity {
            try NativeProjectCheckpointFiles.entryIdentity(root: stage.descriptor.value, expectedRoot: stageIdentity,
                                                           path: leaf, check: stage.validate)
        }
        do {
            try publishMove(path, to: stage, leaf, plan: plan)
            guard try stagedIdentity() == identity else { throw FileActionFailure.unfinishedCheckpoint }
        } catch {
            if (try? stagedIdentity()) != nil { throw FileActionFailure.trashRecoveryPreserved(item.path) }
            throw error
        }
        if await recycle(item) {
            let absent = try NativeProjectCheckpointFiles.withName(name.bytes) { raw in
                var metadata = stat()
                return fstatat(stage.descriptor.value, raw, &metadata, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
            }
            guard absent else { throw FileActionFailure.trashRecoveryPreserved(item.path) }
            return
        }

        do {
            try check()
            guard try parentIdentity(path) == plan.parents[path],
                  try stagedIdentity() == identity else { throw FileActionFailure.unfinishedCheckpoint }
            let result = try fence.performAuthorized(grantID: fence.grantID) {
                NativeProjectCheckpointFiles.rename(from: stage.descriptor.value, leaf, to: root.descriptor.value, path)
            }
            guard result == 0 else { throw NativeProjectCheckpointFiles.systemFailure() }
            guard fsync(stage.descriptor.value) == 0 else { throw NativeProjectCheckpointFiles.systemFailure() }
            try NativeProjectCheckpointFiles.syncParent(root: root.descriptor.value, expectedRoot: key.rootIdentity,
                                                        path: path, check: check)
        } catch {
            throw FileActionFailure.trashRecoveryPreserved(item.path)
        }
        throw FileActionFailure.trashUnavailable
    }

    private func requireMissing(_ path: ProjectRelativePath) throws -> NativeProjectCheckpointFile {
        let current = try capture(path)
        guard current.data == nil else { throw FileActionFailure.destinationExists }
        return current
    }

    private func importSource(_ source: URL) throws -> ImportSnapshot {
        try requireOutsideProject(source)
        let scope = source.startAccessingSecurityScopedResource()
        defer { if scope { source.stopAccessingSecurityScopedResource() } }
        let folder = try pickedFolder(source.deletingLastPathComponent())
        let leaf = try source.withUnsafeFileSystemRepresentation { raw in
            guard let raw else { throw FileActionFailure.sourceChanged }
            let name = Data(bytes: raw, count: strlen(raw)).split(separator: 47).last
            guard let name else { throw FileActionFailure.sourceChanged }
            return try ProjectRawName(bytes: Data(name))
        }
        let path = try ProjectRelativePath.root.appending(leaf)
        let parentID = try Self.fileIdentity(folder)
        func validateSourceFolder() throws { try check(); try folder.validate(); try requireOutsideProject(source) }
        let entryID: ProjectFileIdentity
        do {
            entryID = try NativeProjectCheckpointFiles.entryIdentity(root: folder.descriptor.value, expectedRoot: parentID,
                                                                      path: path, check: validateSourceFolder)
        } catch {
            throw FileActionFailure.sourceChanged
        }
        let image = try NativeProjectCheckpointFiles.capture(root: folder.descriptor.value, expectedRoot: parentID,
            path: path, expectedFileIdentity: entryID, stripPickerMarker: true, check: validateSourceFolder)
        guard image.data != nil else { throw FileActionFailure.sourceChanged }
        return ImportSnapshot(image: image, folder: parentID, entry: entryID)
    }

    private func pickedFolder(_ url: URL) throws -> AgentWorkspaceRoot {
        try NativeAgentProtectedPaths.fusionPrivateStorage.validateGrantRoot(url)
        let picked = try AgentWorkspaceRoot(url: url)
        try NativeAgentProtectedPaths.fusionPrivateStorage.validateGrantRoot(url, openedRootDescriptor: picked.descriptor.value)
        return picked
    }

    private func requireOutsideProject(_ url: URL, opened: Int32? = nil) throws {
        do {
            try NativeAgentProtectedPaths(protectedRoots: [root.url]).validateGrantRoot(url, openedRootDescriptor: opened)
        } catch NativeAgentProtectedPathFailure.privateStorage {
            throw FileActionFailure.outsideProjectRequired
        }
    }

    private static func fileIdentity(_ folder: AgentWorkspaceRoot) throws -> ProjectFileIdentity {
        var info = stat()
        guard fstat(folder.descriptor.value, &info) == 0 else { throw NativeProjectCheckpointFiles.systemFailure() }
        return try ProjectDescriptorIdentity(metadata: info).fileIdentity
    }

    private static func missing(_ path: ProjectRelativePath) -> NativeProjectCheckpointFile {
        .init(path: path, data: nil, mode: nil)
    }

    private static func copy(_ image: NativeProjectCheckpointFile, to path: ProjectRelativePath) -> NativeProjectCheckpointFile {
        .init(path: path, data: image.data, mode: image.mode, groupID: image.groupID,
              provenance: image.provenance, isDirectory: image.isDirectory)
    }

    private func capture(_ path: ProjectRelativePath, identity: ProjectFileIdentity? = nil) throws -> NativeProjectCheckpointFile {
        try NativeProjectCheckpointFiles.capture(root: root.descriptor.value, expectedRoot: key.rootIdentity,
                                                 path: path, expectedFileIdentity: identity, check: check)
    }

    private func check() throws {
        try Task.checkCancellation()
        guard fence.authorize(grantID: fence.grantID) else { throw ProjectAccessError.staleSelection }
        try root.validate()
    }
}
