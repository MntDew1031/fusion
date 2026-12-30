import CryptoKit
import Darwin
import Foundation
import FusionCore

protocol NativeGitIndexMutationOperating: NativeGitRepositoryWriterOwner {
    var operationID: UUID { get }
    var generation: UUID { get }
    var selection: ProjectSelectionContext { get }
    var intent: NativeGitIndexMutationIntent { get }
    var latestOutcome: NativeGitIndexMutationOperation.Outcome? { get }
    func result() async -> NativeGitIndexMutationOperation.Outcome
    func cancel()
    func drain() async -> Bool
}

/// One native whole-file action. Register before result(), retain the action
/// scope and this owner through drain, and refresh repository observations after
/// any committed/unknown result. Git children can write only private scratch.
/// No caller-supplied executable, shell, live index URL or decoded journal grants
/// publication authority. External writers still use cooperative index.lock.
final class NativeGitIndexMutationOperation: NativeGitIndexMutationOperating, @unchecked Sendable {
    enum Failure: Error, Equatable, Sendable {
        case cancelled, timedOut, accessRevoked, leaseNotOwned, busy, indexLocked
        case staleSelection, repositoryChanged, unsupportedRepository, unsupportedTool
        case commandFailed, malformedResponse, tooLarge, unavailable, cleanupIncomplete
        case emptyMessage, emptyIndex, hookFailed
        case recoveryRequired, storageFull, unsupportedStorage, differentRecoveryVolume, recoveryMetadataProtected
        case discardRecoveryUnavailable
    }
    enum IndexDisposition: Equatable, Sendable {
        case notCommitted, committed(NativeGitIndexLock.Published), publicationUnknown
    }
    struct Outcome: Sendable {
        struct CommitAllStop: Sendable {
            enum Reason: Sendable {
                case accessChanged, readUnavailable, repositoryChanged, headChanged, indexChanged
                case recoverySetChanged, conflictsAppeared, fileSetChanged
                case stageFailed, stagePublicationUnknown, cleanupIncomplete, cancelled
            }
            let stagedCount: Int
            let totalCount: Int
            let reason: Reason
            var stagesOnly = false
        }
        let operationID: UUID
        let generation: UUID
        let selection: ProjectSelectionContext
        let intent: NativeGitIndexMutationIntent
        let index: IndexDisposition
        let blob: NativeGitBlobInstallation.Receipt?
        let failure: Failure?
        let needsInspection: Bool
        let isSettled: Bool
        var commitHash: String? = nil
        var diagnostic: String? = nil
        var discarded: Bool = false
        var branchResult: String? = nil
        var worktreeResult: String? = nil
        // Session-owned batch context; the physical Stage/Commit receipt above
        // stays intact even when a later continuation is refused.
        var commitAllStop: CommitAllStop? = nil
        var stageAllCompletedCount: Int? = nil
    }
    enum Phase: Equatable, Sendable {
        case notStarted, minting, claiming, locating, observing, preparing
        case allocatingJournal, acquiringLock, installingBlob, preparingLock
        case finalValidation, publishing, finalizing, cleaning, settled
    }
    struct TestHooks: Sendable {
        var checkpoint: (@Sendable (Phase) -> Void)?
        var process: NativeOwnedReadProcess.TestHooks?
    }

    let operationID: UUID
    let generation: UUID
    let selection: ProjectSelectionContext
    let intent: NativeGitIndexMutationIntent
    private let authorization: ProjectRepositoryIndexAuthorization
    private var actionScope: ProjectRepositoryIndexActionScope?
    private let hunk: NativeGitHunkSelection?
    private let anchor: NativeGitPreviewSelection
    private let service: any ProjectRepositoryIndexWriteServing
    private let registry: NativeGitRepositoryWriterRegistry
    private let journalRoot: URL
    private let discardCheckpoints: NativeProjectCheckpointStore?
    private let deadline: ContinuousClock.Instant
    private let budget: ProjectResourceBudget
    private let hooks: TestHooks
    private let stateLock = NSLock()
    private var task: Task<Outcome, Never>?
    private var cleanupTask: Task<Bool, Never>?
    private var cancelled = false, workFinished = false, settled = false, ownsLease = false
    private var cleanupDeadline: ContinuousClock.Instant?
    private var phase = Phase.notStarted
    private var lease: (any ProjectRepositoryIndexWriteLease)?
    private var reservation: NativeGitRepositoryWriterRegistry.Reservation?
    private var contentReservation: ProjectResourceBudget.Reservation?
    private var locator: NativeGitToolLocator.Operation?
    private var process: NativeOwnedReadProcess?
    private var admission: NativeOwnedReadProcess.Admission?
    private var scratch: NativeGitIndexMutationScratch?
    private var journal: NativeGitIndexJournal?
    private var journalHandle: NativeGitIndexJournal.PreparedHandle?
    private var indexLock: NativeGitIndexLock?
    private var installer: NativeGitBlobInstallation?
    private var objectsDescriptor: Int32?
    private var objectsReservation: ProjectResourceBudget.Reservation?
    private var commitGate: NativeGitIndexCommitAdmission?
    // Written by the serial run/cleanup task; published only through outcome().
    private var disposition = IndexDisposition.notCommitted
    private var discarded = false
    private var discardInspectionName: String?
    private var blobReceipt: NativeGitBlobInstallation.Receipt?
    private var failure: Failure?
    private var needsInspection = false

    init(authorization: ProjectRepositoryIndexAuthorization,
         actionScope: ProjectRepositoryIndexActionScope, anchor: NativeGitPreviewSelection,
         service: any ProjectRepositoryIndexWriteServing, journalRoot: URL,
         discardCheckpoints: NativeProjectCheckpointStore? = nil,
         registry: NativeGitRepositoryWriterRegistry = .shared,
         operationID: UUID = UUID(), generation: UUID = UUID(),
         deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(15)),
         budget: ProjectResourceBudget, hooksForTesting: TestHooks = .init(), hunk: NativeGitHunkSelection? = nil) {
        self.authorization = authorization; self.actionScope = actionScope; self.anchor = anchor
        selection = authorization.selection; intent = authorization.intent
        self.service = service; self.journalRoot = journalRoot; self.registry = registry
        self.discardCheckpoints = discardCheckpoints
        self.operationID = operationID; self.generation = generation; self.deadline = deadline
        self.budget = budget; hooks = hooksForTesting
        self.hunk = hunk ?? authorization.intent.hunk
    }
    var isSettled: Bool { stateLock.withLock { settled } }
    /// Original result() remains immutable; a later physical cleanup may update
    /// settlement/attention without replaying the action or changing its receipt.
    var latestOutcome: Outcome? {
        let finished = stateLock.withLock { workFinished }
        return finished ? outcome() : nil
    }
    var currentPhase: Phase { stateLock.withLock { phase } }
    private func sharedTask() -> Task<Outcome, Never> {
        stateLock.withLock {
            if let task { return task }
            let created = Task { [self] in await run() }
            task = created; return created
        }
    }
    func result() async -> Outcome {
        if Task.isCancelled { cancel() }
        let shared = sharedTask()
        return await withTaskCancellationHandler { await shared.value } onCancel: { self.cancel() }
    }
    func cancel() {
        let children = stateLock.withLock { () -> (NativeOwnedReadProcess?, NativeGitToolLocator.Operation?, NativeGitIndexCommitAdmission?) in
            cancelled = true
            if cleanupDeadline == nil { cleanupDeadline = .now.advanced(by: .seconds(5)) }
            admission?.cancel()
            return (process, locator, commitGate)
        }
        // Never hold the operation lock while joining a synchronous publication.
        children.2?.cancel(); children.0?.cancel(); children.1?.cancel()
        _ = sharedTask()
    }
    func drain() async -> Bool {
        cancel()
        while true {
            if isSettled { return true }
            _ = beginCleanupIfPossible()
            let end = stateLock.withLock { cleanupDeadline! }
            if ContinuousClock.now >= end { return isSettled }
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { continuation.resume() }
            }
        }
    }
    private func checkpoint(_ phase: Phase) {
        stateLock.withLock { self.phase = phase }; hooks.checkpoint?(phase)
    }
    private func check() throws {
        let live = try stateLock.withLock { () throws -> (any ProjectRepositoryIndexWriteLease)? in
            if cancelled { throw Failure.cancelled }
            if ContinuousClock.now >= deadline { throw Failure.timedOut }
            return ownsLease ? lease : nil
        }
        do { try live?.actionLiveness.validate(); try live?.serviceLiveness.validate() }
        catch { throw Failure.accessRevoked }
    }
    private func validate(_ lease: any ProjectRepositoryIndexWriteLease) async throws {
        try check()
        do { try await lease.validate() } catch { throw Failure.accessRevoked }
        try check()
    }
    private func run() async -> Outcome {
        do {
            checkpoint(.minting)
            let minted = try await service.indexWriteLease(authorization: authorization, owner: self)
            // Adopt before checking cancellation or any late selection mismatch.
            stateLock.withLock { lease = minted }
            checkpoint(.claiming)
            do { try await minted.claim() } catch { throw Failure.leaseNotOwned }
            stateLock.withLock { ownsLease = true }
            try await validate(minted)
            try validateRequest(minted)
            let held = try registry.acquire(key: minted.repositoryKey, owner: self)
            stateLock.withLock { reservation = held }
            contentReservation = try budget.reserve([.init(.activeContentRead)], windowID: selection.windowID)
            let repository = try repositoryPath(minted)
            let storage = NativeGitIndexMutationScratch(budget: budget)
            scratch = storage // Retain before mkdtemp/open/other fallible allocation.
            let locations = try storage.allocate(check: check)
            checkpoint(.locating)
            let resolver = try NativeGitToolLocator.Operation(scratch: locations.locator,
                cwdDescriptor: locations.locatorDescriptor, lifetime: self, deadline: deadline)
            stateLock.withLock { locator = resolver; if cancelled { resolver.cancel() } }
            let resolved = await resolver.result()
            guard resolver.isSettled else { throw Failure.cleanupIncomplete }
            stateLock.withLock { locator = nil }
            try await validate(minted)
            guard case .ready(let tool) = resolved else { throw Failure.unsupportedTool }
            let sandbox = try NativeGitIndexMutationSandbox.prepare(tool: tool, repository: repository,
                scratch: locations.home, layout: minted.linkedLayout)
            try await transact(minted, repository: repository, sandbox: sandbox, storage: storage)
        } catch {
            failure = mapped(error)
            if let discardError = error as? NativeGitDiscardOperation.Failure,
               case .publicationUnknown(let name) = discardError {
                needsInspection = true; discardInspectionName = name
            }
            // The leaf decision survives throw/cancel after an irreversible syscall.
            if let gate = commitGate {
                switch gate.state {
                case .committed(let receipt): disposition = .committed(receipt)
                case .publicationUnknown: disposition = .publicationUnknown; needsInspection = true
                default: break
                }
            }
            if let installer {
                blobReceipt = installer.receipt
                if installer.phase == .publicationUnknown { needsInspection = true }
            }
        }
        stateLock.withLock { workFinished = true }
        if let cleanup = beginCleanupIfPossible() { _ = await cleanup.value }
        return outcome()
    }
    private func outcome() -> Outcome {
        stateLock.withLock {
            Outcome(operationID: operationID, generation: generation, selection: selection, intent: intent,
                index: disposition, blob: blobReceipt, failure: failure,
                needsInspection: needsInspection || !settled, isSettled: settled,
                diagnostic: discardInspectionName, discarded: discarded)
        }
    }

    private func validateRequest(_ lease: any ProjectRepositoryIndexWriteLease) throws {
        guard lease.selection == selection, lease.intent == intent, anchor.project == selection,
              anchor.paneID == authorization.paneID,
              anchor.statusOperationID == intent.statusOperationID,
              anchor.statusGeneration == intent.statusGeneration, anchor.sessionID == intent.sessionID,
              anchor.entry.path.bytes == intent.rawPath else { throw Failure.staleSelection }
        switch intent.action {
        case .stage:
            guard (anchor.scope == .untracked && anchor.entry.kind == .untracked) ||
                    (anchor.scope == .workingTree && anchor.entry.kind == .ordinary &&
                     anchor.entry.worktreeStatus != nil && anchor.entry.worktreeStatus != 46) else { throw Failure.staleSelection }
        case .unstage:
            guard anchor.scope == .staged, anchor.entry.kind == .ordinary,
                  anchor.entry.indexStatus != nil, anchor.entry.indexStatus != 46 else { throw Failure.staleSelection }
        case .resolve:
            guard hunk == nil, anchor.scope == .workingTree,
                  anchor.entry.kind == .unmerged,
                  let preview = intent.resolutionPreview, preview.anchor == anchor,
                  case .text(let text) = preview.payload,
                  preview.mutationBinding?.file?.bytes == text.rawBytes,
                  let raw = String(data: text.rawBytes, encoding: .utf8),
                  !NativeGitConflictDocument.hasMarkers(raw) else { throw Failure.staleSelection }
        case .discard:
            guard hunk == nil, anchor.scope == .workingTree, anchor.entry.kind == .ordinary,
                  anchor.entry.worktreeStatus == 77 || anchor.entry.worktreeStatus == 68,
                  intent.discardPreview?.anchor == anchor else { throw Failure.staleSelection }
        default: throw Failure.unsupportedRepository
        }
        if let hunk {
            guard hunk.preview.anchor == anchor, NativeGitHunkSelection.supports(anchor) else { throw Failure.staleSelection }
        }
        guard anchor.entry.modes.allSatisfy({ ["000000", "100644", "100755"].contains($0) }) else { throw Failure.unsupportedRepository }
    }
    private func requireAnchor(_ status: GitStatusSnapshot) throws {
        let matches = status.entries.filter { $0.path.bytes == intent.rawPath }
        guard status.head == anchor.head, status.branch == anchor.branch,
              matches.count == 1, matches[0] == anchor.entry else { throw Failure.repositoryChanged }
    }
    private func capture(_ lease: any ProjectRepositoryIndexWriteLease) throws -> NativeGitRepositoryControls.Capture {
        try check()
        let captured = try NativeGitRepositoryControls.captureIncludingIndex(root: lease.descriptor,
            expectedRoot: selection.rootIdentity, budget: budget, layout: lease.linkedLayout, check: check)
        guard captured.gitIdentity == (try ProjectDescriptorIdentity.read(lease.gitDescriptor)) else { throw Failure.repositoryChanged }
        return captured
    }
    private func freshStatus(_ lease: any ProjectRepositoryIndexWriteLease, sandbox: NativeGitIndexMutationSandbox.Description,
                             repository: URL) async throws -> GitStatusSnapshot {
        let data = try await execute(.status, lease: lease, sandbox: sandbox, repository: repository, limit: 4 * 1_048_576)
        let status = try GitStatusParser.parse(data)
        guard status.entries.allSatisfy({ entry in
            (entry.submodule == nil || entry.submodule == "N...") &&
            (entry.kind == .ordinary || entry.kind == .untracked || entry.kind == .renamed ||
             entry.kind == .copied || intent.action == .resolve && entry.kind == .unmerged) &&
            entry.modes.allSatisfy { ["000000", "100644", "100755"].contains($0) }
        }) else { throw Failure.unsupportedRepository }
        return status
    }
    /// A stale UI row cannot turn newly recognized recovery evidence into an
    /// ordinary Stage action. This observation grants no cleanup authority.
    private func refuseRecoveryStaging(_ lease: any ProjectRepositoryIndexWriteLease,
                                      status: GitStatusSnapshot) throws {
        guard intent.action == .stage, anchor.entry.kind == .untracked else { return }
        let paths = try NativeGitRecoveryMetadata(budget: budget).classify(
            root: lease.descriptor, expectedRoot: selection.rootIdentity, status: status, prioritizing: intent.rawPath, check: check)
        guard !paths.contains(intent.rawPath) else { throw Failure.recoveryMetadataProtected }
    }

    private func transact(_ lease: any ProjectRepositoryIndexWriteLease, repository: URL,
                          sandbox: NativeGitIndexMutationSandbox.Description, storage: NativeGitIndexMutationScratch) async throws {
        if intent.action == .discard {
            try await discard(lease, repository: repository, sandbox: sandbox)
            return
        }
        checkpoint(.observing)
        let original = try capture(lease)
        if let expected = intent.expectedIndex,
           !expected.matches(original.controls.indexSHA256) { throw Failure.repositoryChanged }
        let baseline = try original.controls.indexMutationBaseline()
        let originalProjection = try original.indexBytes.map { try GitIndexValidation.project($0, check: check) }
        let config = try await execute(.configuration, lease: lease, sandbox: sandbox, repository: repository, limit: 1_048_576)
        _ = try GitRepositoryConfiguration.validateForIndexMutation(config)
        let initialStatus = try await freshStatus(lease, sandbox: sandbox, repository: repository)
        try requireAnchor(initialStatus)
        try refuseRecoveryStaging(lease, status: initialStatus)
        let attributes = NativeGitMutationAttributeObservation(budget: budget)
        let attributeSnapshot = try attributes.capture(root: lease.descriptor, expectedRoot: selection.rootIdentity,
            selectedPath: intent.rawPath, index: originalProjection,
            linkedCommon: lease.linkedLayout?.commonDescriptor, check: check)
        let observer = NativeGitSelectedFileObservation(budget: budget)
        var selectedFile: NativeGitSelectedFileObservation.Snapshot?
        var replacement = GitIndexEntryDelta.Replacement.remove
        var newBlob: (bytes: Data, oid: Data, sha256: Data)?
        if let hunk {
            guard let binding = hunk.preview.mutationBinding, binding.indexSHA256 == original.controls.indexSHA256,
                  let file = binding.file else { throw Failure.repositoryChanged }
            try observer.revalidate(file, root: lease.descriptor, check: check)
            selectedFile = file
            let fresh = try await execute(.diff(path: intent.rawPath, staged: intent.action == .unstage),
                lease: lease, sandbox: sandbox, repository: repository, limit: GitSelectedDiff.maximumRawBytes)
            guard case .text(let text) = hunk.preview.payload, fresh == text.rawBytes,
                  try GitSelectedPatch.parse(fresh, expectedPath: intent.rawPath).hunks[hunk.hunk.ordinal] == hunk.hunk else {
                throw Failure.repositoryChanged
            }
        } else {
        switch intent.action {
        case .stage, .resolve:
            let file = try observer.capture(root: lease.descriptor, expectedRoot: selection.rootIdentity,
                path: intent.rawPath, allowAbsent: anchor.scope == .workingTree && anchor.entry.worktreeStatus == 68, check: check)
            selectedFile = file
            if intent.action == .resolve {
                guard file == intent.resolutionPreview?.mutationBinding?.file else { throw Failure.repositoryChanged }
            }
            if let bytes = file.bytes, let metadata = file.file {
                if intent.action == .resolve {
                    guard !NativeGitConflictDocument.hasMarkers(String(decoding: bytes, as: UTF8.self)),
                          String(data: bytes, encoding: .utf8) != nil else { throw Failure.staleSelection }
                }
                // Git's canonical regular mode follows the owner executable bit.
                let mode: UInt32 = metadata.mode & 0o100 != 0 ? 0o100755 : 0o100644
                var framed = Data("blob \(bytes.count)\0".utf8); framed.append(bytes)
                let oid = Data(Insecure.SHA1.hash(data: framed)), digest = Data(SHA256.hash(data: bytes))
                replacement = .file(mode: mode, objectID: oid); newBlob = (bytes, oid, digest)
            }
        case .unstage:
            if let head = try capturedHead() {
                let tree = try await execute(.treeEntry(capturedOID: head, path: intent.rawPath),
                    lease: lease, sandbox: sandbox, repository: repository, limit: GitHeadTreeEntry.maximumBytes)
                if let entry = try GitHeadTreeEntry.parse(tree, expectedPath: intent.rawPath) {
                    replacement = .file(mode: entry.mode, objectID: entry.objectID)
                }
            }
        default: throw Failure.unsupportedRepository
        }
        }
        guard try capture(lease).controls.indexMutationBaseline() == baseline else { throw Failure.repositoryChanged }
        checkpoint(.preparing)
        if let bytes = original.indexBytes {
            try storage.writeCandidateIndex(GitIndexMutationExtensions.prepare(bytes, check: check), check: check)
        } else {
            _ = try await execute(.emptyIndex, lease: lease, sandbox: sandbox, repository: repository, limit: 1024)
        }
        if let hunk {
            try storage.writeSealedPatch(hunk.hunk.patchBytes, check: check)
            _ = try await execute(.applyHunk(reverse: intent.action == .unstage), lease: lease,
                sandbox: sandbox, repository: repository, limit: 1024)
            let applied = try GitIndexValidation.project(storage.readCandidateIndex(check: check).bytes, check: check)
            guard let entry = applied.entries.first(where: { $0.rawPath == intent.rawPath }),
                  entry.mode == originalProjection?.entries.first(where: { $0.rawPath == intent.rawPath })?.mode else {
                throw Failure.malformedResponse
            }
            let bytes = try await execute(.candidateBlob(objectID: entry.objectID), lease: lease,
                sandbox: sandbox, repository: repository, limit: NativeGitSelectedFileObservation.maximumBytes)
            let oid = Data(Insecure.SHA1.hash(data: Data("blob \(bytes.count)\0".utf8) + bytes))
            guard oid == entry.objectID else { throw Failure.malformedResponse }
            replacement = .file(mode: entry.mode, objectID: oid)
            newBlob = (bytes, oid, Data(SHA256.hash(data: bytes)))
        }
        var loose: NativeGitIndexMutationScratch.Capture?
        if let newBlob {
            try storage.writeSealedInput(newBlob.bytes, check: check)
            let output = try await execute(.hashCapturedBlob, lease: lease, sandbox: sandbox, repository: repository, limit: 41)
            guard output == Data((Self.hex(newBlob.oid) + "\n").utf8) else { throw Failure.malformedResponse }
            let captured = try storage.readLooseObject(objectID: newBlob.oid, check: check)
            let verified = try NativeGitLooseBlobVerification.verify(compressed: captured.bytes, capturedBytes: newBlob.bytes,
                expectedGitSHA1: newBlob.oid, expectedNativeSHA256: newBlob.sha256, check: check)
            try storage.acceptVerifiedLooseObject(captured, verification: verified)
            loose = captured
        }
        if hunk == nil {
        if intent.action == .resolve {
            _ = try await execute(.add(path: intent.rawPath), lease: lease, sandbox: sandbox, repository: repository, limit: 1024)
        } else {
        switch replacement {
        case .remove:
            _ = try await execute(.remove(path: intent.rawPath), lease: lease, sandbox: sandbox, repository: repository, limit: 1024)
        case .file(let mode, let oid):
            _ = try await execute(.cacheInfo(path: intent.rawPath, mode: mode, objectID: oid),
                lease: lease, sandbox: sandbox, repository: repository, limit: 1024)
        }
        }
        }
        let generated = try storage.readCandidateIndex(check: check).bytes
        // read-tree --empty creates TREE even with cache generation disabled.
        // Drop only the reviewed derived-cache set after Git preparation too;
        // preserve REUC exactly and reject unknown extensions before publication.
        let candidate = try GitIndexMutationExtensions.prepare(generated, check: check)
        let candidateProjection = try GitIndexValidation.project(candidate, check: check)
        try GitIndexEntryDelta.validate(original: originalProjection, candidate: candidateProjection,
            selectedPath: intent.rawPath, replacement: replacement,
            resolvingConflict: intent.action == .resolve, check: check)
        try GitIndexMutationExtensions.validate(original: original.indexBytes, candidate: candidate,
            resolvedPath: intent.action == .resolve ? intent.rawPath : nil,
            originalEntries: originalProjection?.entries ?? [], check: check)
        try await validate(lease)
        guard try capture(lease).controls.indexMutationBaseline() == baseline else { throw Failure.repositoryChanged }
        checkpoint(.allocatingJournal)
        typealias Record = NativeGitIndexJournalRecord
        let oldPayload = try original.indexBytes.map { bytes -> Record.Original in
            guard let identity = original.indexIdentity else { throw Failure.repositoryChanged }
            return .init(identity: identity.fileIdentity.bytes, payload: Self.payload(bytes))
        }
        let record = Record.Intent(operationID: operationID, generation: generation,
            profileID: selection.profileID.rawValue, projectID: selection.grantID.rawValue,
            rootIdentity: selection.rootIdentity.bytes, gitIdentity: try ProjectDescriptorIdentity.read(lease.gitDescriptor).fileIdentity.bytes,
            action: intent.action == .resolve ? .resolve : intent.action == .stage ? .stage : (hunk == nil ? .unstage : .unstageHunk), rawPath: intent.rawPath,
            capturedHead: try capturedHead(), original: oldPayload, candidate: Self.payload(candidate),
            plannedBlob: newBlob.map { .init(objectID: $0.oid, content: Self.payload($0.bytes)) })
        let recoveryRoot = try NativeGitIndexRecoveryLocation.resolve(preferredRoot: journalRoot,
            repository: .init(url: repository, identity: selection.rootIdentity), budget: budget, check: check)
        let journal = try NativeGitIndexJournal(intent: record, rootURL: recoveryRoot, budget: budget)
        self.journal = journal
        try journal.allocate(original: original.indexBytes, candidate: candidate, check: check)
        checkpoint(.acquiringLock)
        try await validate(lease)
        let writer = try NativeGitIndexLock.acquire(parent: lease.gitDescriptor,
            expectedParent: .read(lease.gitDescriptor), budget: budget)
        indexLock = writer
        guard try capture(lease).controls.indexMutationBaseline() == baseline else { throw Failure.repositoryChanged }
        if let newBlob, let loose {
            checkpoint(.installingBlob)
            guard let expected = original.objectsIdentity else { throw Failure.repositoryChanged }
            let slot = try budget.reserve([.init(.fileDescriptor)])
            objectsReservation = slot
            let fd = try ProjectContentPOSIXFileSystem().openDirectory(at: Data("objects".utf8), in: lease.commonGitDescriptor)
            objectsDescriptor = fd
            guard try ProjectDescriptorIdentity.read(fd) == expected else { throw Failure.repositoryChanged }
            let installer = NativeGitBlobInstallation(objects: fd, expectedObjects: expected, budget: budget)
            self.installer = installer
            blobReceipt = try installer.install(compressed: loose.bytes, capturedBytes: newBlob.bytes,
                expectedGitSHA1: newBlob.oid, expectedNativeSHA256: newBlob.sha256, check: check)
        }
        checkpoint(.preparingLock)
        let prepared = try writer.prepare(candidate: candidate, check: check)
        let verifiedBlob: Record.VerifiedBlob? = blobReceipt.map {
            .init(objectID: $0.verification.gitSHA1, disposition: $0.disposition == .installedNew ? .installedNew : .reusedExisting)
        }
        let handle = try journal.prepare(lock: prepared, verifiedBlob: verifiedBlob, check: check)
        journalHandle = handle
        checkpoint(.finalValidation)
        let finalStatus = try await freshStatus(lease, sandbox: sandbox, repository: repository)
        try requireAnchor(finalStatus)
        try refuseRecoveryStaging(lease, status: finalStatus)
        let finalConfig = try await execute(.configuration, lease: lease, sandbox: sandbox, repository: repository, limit: 1_048_576)
        guard config == finalConfig else { throw Failure.repositoryChanged }
        checkpoint(.publishing)
        try await validate(lease)
        guard try capture(lease).controls.indexMutationBaseline() == baseline,
              Data(try repositoryPath(lease).path.utf8) == Data(repository.path.utf8) else { throw Failure.repositoryChanged }
        try attributes.revalidate(attributeSnapshot, root: lease.descriptor, index: originalProjection,
            linkedCommon: lease.linkedLayout?.commonDescriptor, check: check)
        if let selectedFile { try observer.revalidate(selectedFile, root: lease.descriptor, check: check) }
        if let installer, let newBlob { try installer.revalidateInstalledObject(capturedBytes: newBlob.bytes, check: check) }
        try sandbox.revalidate()
        let gate = NativeGitIndexCommitAdmission(action: lease.actionLiveness, service: lease.serviceLiveness, deadline: deadline)
        try stateLock.withLock {
            guard !cancelled else { throw Failure.cancelled }
            commitGate = gate
        }
        try journal.verifyPreparedCopy(handle, check: check)
        let published = try gate.publish(lock: writer, journal: journal, handle: handle)
        disposition = .committed(published)
        // Cancellation cannot turn committed into failed/no-change. Finalization
        // has one bounded allowance and keeps all borrowed descriptors retained.
        checkpoint(.finalizing)
        let end = ContinuousClock.now.advanced(by: .seconds(5))
        var synchronized = false
        do { try writer.synchronizePublishedNamespace(); synchronized = true }
        catch { needsInspection = true }
        do {
            try journal.recordCommitted(handle, publication: published, namespaceSynchronized: synchronized) {
                guard ContinuousClock.now < end else { throw Failure.timedOut }
            }
        } catch { needsInspection = true }
    }

    private func discard(_ lease: any ProjectRepositoryIndexWriteLease, repository: URL,
                         sandbox: NativeGitIndexMutationSandbox.Description) async throws {
        checkpoint(.observing)
        guard let preview = intent.discardPreview, preview.anchor == anchor,
              let binding = preview.mutationBinding, let file = binding.file else { throw Failure.staleSelection }
        let original = try capture(lease)
        let baseline = try original.controls.indexMutationBaseline()
        guard let index = original.indexBytes, binding.indexSHA256 == original.controls.indexSHA256 else {
            throw Failure.repositoryChanged
        }
        let projection = try GitIndexValidation.project(index, check: check)
        let entries = projection.entries.filter { $0.rawPath == intent.rawPath }
        guard entries.count == 1, let entry = entries.first, entry.stage == 0,
              entry.mode == 0o100644 || entry.mode == 0o100755,
              !entry.assumeValid, !entry.intentToAdd else { throw Failure.unsupportedRepository }
        let config = try await execute(.configuration, lease: lease, sandbox: sandbox,
            repository: repository, limit: 1_048_576)
        _ = try GitRepositoryConfiguration.validateForIndexMutation(config)
        try requireAnchor(await freshStatus(lease, sandbox: sandbox, repository: repository))
        let observer = NativeGitSelectedFileObservation(budget: budget)
        try observer.revalidate(file, root: lease.descriptor, check: check)
        let bytes = try await execute(.blob(objectID: entry.objectID), lease: lease,
            sandbox: sandbox, repository: repository, limit: NativeGitSelectedFileObservation.maximumBytes)
        var framed = Data("blob \(bytes.count)\0".utf8); framed.append(bytes)
        guard Data(Insecure.SHA1.hash(data: framed)) == entry.objectID else { throw Failure.malformedResponse }
        guard let discardCheckpoints else { throw Failure.discardRecoveryUnavailable }
        let relative = try ProjectRelativePath(components: intent.rawPath.split(separator: 47).map {
            try ProjectRawName(bytes: Data($0))
        })
        let key = NativeProjectCheckpointStore.ProjectKey(profileID: selection.profileID, rootIdentity: selection.rootIdentity)
        let before: NativeProjectCheckpointFile
        do {
            before = try NativeProjectCheckpointFiles.capture(root: lease.descriptor,
                expectedRoot: selection.rootIdentity, path: relative,
                expectedFileIdentity: file.file?.identity.fileIdentity, check: check)
        } catch { throw Failure.discardRecoveryUnavailable }
        guard before.data == file.bytes else { throw Failure.repositoryChanged }
        let mode = NativeGitDiscardOperation.stagedPermissions(existingMode: file.file?.mode, indexMode: entry.mode)
        let planned = NativeProjectCheckpointFile(path: relative, data: bytes, mode: UInt16(mode),
            groupID: before.groupID, provenance: before.provenance)
        let backup: NativeProjectCheckpointStore.Checkpoint
        do {
            backup = try await discardCheckpoints.createDurablyVerified(project: key, files: [before], plannedAfter: [planned])
        } catch { throw Failure.discardRecoveryUnavailable }
        var publicationAttempted = false
        do {
            checkpoint(.finalValidation)
            try requireAnchor(await freshStatus(lease, sandbox: sandbox, repository: repository))
            guard config == (try await execute(.configuration, lease: lease, sandbox: sandbox,
                repository: repository, limit: 1_048_576)) else { throw Failure.repositoryChanged }
            try await validate(lease)
            guard try capture(lease).controls == original.controls,
                  Data(try repositoryPath(lease).path.utf8) == Data(repository.path.utf8) else {
                throw Failure.repositoryChanged
            }
            try observer.revalidate(file, root: lease.descriptor, check: check)
            try sandbox.revalidate()
            checkpoint(.acquiringLock)
            let writer = try NativeGitIndexLock.acquire(parent: lease.gitDescriptor,
                expectedParent: .read(lease.gitDescriptor), budget: budget)
            indexLock = writer
            checkpoint(.publishing)
            let retained: NativeProjectCheckpointStore.Checkpoint
            do { retained = try await discardCheckpoints.load(id: backup.id, project: key) }
            catch { throw Failure.discardRecoveryUnavailable }
            guard !retained.isVerified, retained.files == backup.files,
                  retained.files.first?.before.provenance == before.provenance,
                  retained.files.first?.plannedAfter.provenance == planned.provenance else {
                throw Failure.discardRecoveryUnavailable
            }
            try await validate(lease)
            guard try capture(lease).controls.indexMutationBaseline() == baseline,
                  Data(try repositoryPath(lease).path.utf8) == Data(repository.path.utf8) else {
                throw Failure.repositoryChanged
            }
            try sandbox.revalidate()
            try NativeGitDiscardOperation.restore(root: lease.descriptor, expectedRoot: selection.rootIdentity,
                path: intent.rawPath, expectedFile: file, indexBytes: index, blobBytes: bytes,
                budget: budget, check: check, admitPublication: { move in
                    try lease.actionLiveness.withAdmission {
                        try lease.serviceLiveness.withAdmission {
                            try stateLock.withLock {
                                guard !cancelled else { throw Failure.cancelled }
                                guard ContinuousClock.now < deadline else { throw Failure.timedOut }
                            }
                            publicationAttempted = true
                            return move()
                        }
                    }
                })
        } catch {
            if !publicationAttempted {
                do { try await discardCheckpoints.retireUnpublishedDiscard(backup) }
                catch {
                    needsInspection = true
                    discardInspectionName = "Discard did not replace the file. Check Project Checkpoints for a saved copy that could not be cleared."
                }
            }
            throw error
        }
        discarded = true
        checkpoint(.finalizing)
        do {
            let after = try NativeProjectCheckpointFiles.capture(root: lease.descriptor,
                expectedRoot: selection.rootIdentity, path: relative, check: check)
            _ = try await discardCheckpoints.markVerified(id: backup.id, project: key, expectedAfter: [after])
        } catch {
            needsInspection = true
            discardInspectionName = "Fusion could not verify the final checkpoint. Review the saved copy in Project Checkpoints before retrying."
        }
    }

    private func execute(_ command: NativeGitIndexMutationSandbox.Command,
                         lease: any ProjectRepositoryIndexWriteLease,
                         sandbox: NativeGitIndexMutationSandbox.Description, repository: URL, limit: Int) async throws -> Data {
        try await validate(lease)
        guard Data(try repositoryPath(lease).path.utf8) == Data(repository.path.utf8) else { throw Failure.repositoryChanged }
        let invocation = try sandbox.invocation(for: command)
        try invocation.revalidate()
        let child = try stateLock.withLock { () throws -> NativeOwnedReadProcess in
            guard !cancelled else { throw Failure.cancelled }
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
            let request = NativeOwnedReadProcess.Admission(deadline: deadline)
            admission = request
            let limits = NativeOwnedReadProcess.Limits(stdoutBytes: limit, stderrBytes: 32 * 1024)
            let child: NativeOwnedReadProcess
            if let hook = hooks.process {
                child = try NativeOwnedReadProcess.launchForTesting(executable: invocation.executable,
                    arguments: invocation.arguments, cwdDescriptor: lease.descriptor,
                    environment: invocation.environment, lifetime: self, admission: request, limits: limits, hooks: hook)
            } else {
                child = try NativeOwnedReadProcess.launch(executable: invocation.executable,
                    arguments: invocation.arguments, cwdDescriptor: lease.descriptor,
                    environment: invocation.environment, lifetime: self, admission: request, limits: limits)
            }
            process = child; return child
        }
        let result = await child.result()
        let capture: NativeOwnedReadProcess.Capture
        switch result { case .settled(let value), .incomplete(let value): capture = value }
        guard capture.snapshot.cleanup == .settled else {
            stateLock.withLock { if cleanupDeadline == nil { cleanupDeadline = .now } }
            throw Failure.cleanupIncomplete
        }
        stateLock.withLock { process = nil; admission = nil }
        try await validate(lease)
        switch capture.snapshot.termination {
        case .outputLimit: throw Failure.tooLarge
        case .cancelled: throw Failure.cancelled
        case .timedOut: throw Failure.timedOut
        default: break
        }
        guard capture.snapshot.termination == .exited, capture.exitCode == 0,
              capture.snapshot.stdoutEOF, capture.snapshot.stderrEOF, capture.snapshot.readersClosed,
              capture.snapshot.process == .confirmed, capture.stderr.isEmpty else { throw Failure.commandFailed }
        return capture.stdout
    }
    private func repositoryPath(_ lease: any ProjectRepositoryIndexWriteLease) throws -> URL {
        try check()
        guard try ProjectDescriptorIdentity.read(lease.descriptor).fileIdentity == selection.rootIdentity else { throw Failure.repositoryChanged }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(lease.descriptor, F_GETPATH, &path) == 0, let end = path.firstIndex(of: 0) else { throw Failure.unavailable }
        let bytes = Data(path.prefix(end).map { UInt8(bitPattern: $0) })
        guard let text = String(data: bytes, encoding: .utf8), Data(text.utf8) == bytes else { throw Failure.unsupportedRepository }
        let url = URL(fileURLWithPath: text, isDirectory: true)
        try NativeGitReadSandbox.validateDirectory(url)
        var named = stat()
        guard lstat(text, &named) == 0, try ProjectDescriptorIdentity(metadata: named).fileIdentity == selection.rootIdentity else { throw Failure.repositoryChanged }
        return url
    }
    private func capturedHead() throws -> Data? {
        guard case .commit(let text) = anchor.head else { return nil }
        let bytes = Array(text.utf8)
        guard bytes.count == 40 else { throw Failure.malformedResponse }
        var result = Data()
        for offset in stride(from: 0, to: 40, by: 2) {
            guard let high = Self.nibble(bytes[offset]), let low = Self.nibble(bytes[offset + 1]) else { throw Failure.malformedResponse }
            result.append(high * 16 + low)
        }
        guard result.contains(where: { $0 != 0 }) else { throw Failure.malformedResponse }
        return result
    }
    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte { case 48...57: byte - 48; case 97...102: byte - 87; default: nil }
    }
    private static func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
    private static func payload(_ bytes: Data) -> NativeGitIndexJournalRecord.Payload {
        .init(byteCount: bytes.count, sha256: Data(SHA256.hash(data: bytes)))
    }
    private func beginCleanupIfPossible() -> Task<Bool, Never>? {
        stateLock.withLock {
            if let cleanupTask { return cleanupTask }
            guard workFinished, locator == nil || locator!.isSettled,
                  process == nil || process!.snapshot.cleanup == .settled else { return nil }
            process = nil; admission = nil; locator = nil
            let created = Task { [self] in await clean() }
            cleanupTask = created; return created
        }
    }
    private func clean() async -> Bool {
        checkpoint(.cleaning)
        // All synchronous workers and original process/EOF owners have returned.
        // Retained uncertain bytes are not live resources and are never replayed.
        var inspect = needsInspection || failure == .recoveryRequired
        if let installer {
            stateLock.withLock { blobReceipt = installer.receipt }
            if installer.closeAfterDrain() == .retainedForInspection { inspect = true }
        }
        if let indexLock, indexLock.closeAfterDrain() == .retainedForInspection { inspect = true }
        if let scratch, scratch.closeAfterDrain() == .retainedForInspection { inspect = true }
        if disposition == .notCommitted, !inspect, let journal, journal.createdAttempt {
            let end = ContinuousClock.now.advanced(by: .seconds(5))
            let check: () throws -> Void = { if ContinuousClock.now >= end { throw Failure.timedOut } }
            do {
                if journal.phase == .allocated { try journal.recordAbortedBeforePreparation(check: check) }
                else if journal.phase == .prepared, let handle = journalHandle { try journal.recordAborted(handle, check: check) }
                else if journal.phase != .aborted { inspect = true }
            } catch { inspect = true }
        }
        journal?.closeAfterDrain()
        if let fd = objectsDescriptor { Darwin.close(fd) }
        objectsDescriptor = nil; objectsReservation?.release(); objectsReservation = nil
        if ownsLease, let lease { await lease.closeAfterDrain() }
        contentReservation?.release(); contentReservation = nil
        let release = stateLock.withLock { () -> NativeGitRepositoryWriterRegistry.Reservation? in
            scratch = nil; installer = nil; indexLock = nil; journal = nil; journalHandle = nil
            lease = nil; actionScope = nil; ownsLease = false
            needsInspection = inspect; settled = true; phase = .settled
            return reservation
        }
        if let release { _ = registry.release(release) }
        return true
    }
    private func mapped(_ error: Error) -> Failure {
        if let value = error as? Failure { return value }
        if error is CancellationError { return .cancelled }
        if let error = error as? NativeGitRepositoryWriterRegistry.Failure {
            return error == .busy || error == .ownerAlreadyReserved ? .busy : .unavailable
        }
        if let error = error as? NativeGitIndexLockError {
            switch error { case .busy: return .indexLocked; default: return .unavailable }
        }
        if let error = error as? NativeGitIndexCommitAdmission.Failure {
            return error == .cancelled ? .cancelled : error == .timedOut ? .timedOut : .accessRevoked
        }
        if error is ProjectAccessError { return .accessRevoked }
        if let value = error as? NativeGitRecoveryOperation.Failure {
            switch value {
            case .changed: return .repositoryChanged
            case .unsafeStorage: return .unsupportedStorage
            case .cancelled: return .cancelled
            case .timedOut: return .timedOut
            default: return .unavailable
            }
        }
        if let value = error as? NativeGitIndexJournal.Failure {
            switch value {
            case .recoveryRequired, .changed: return .recoveryRequired
            case .quota: return .storageFull
            case .unsafeStorage: return .unsupportedStorage
            case .differentRepositoryVolume: return .differentRecoveryVolume
            case .busy: return .busy
            case .invalidState, .io: return .unavailable
            }
        }
        if let value = error as? NativeGitRepositoryControls.Failure {
            switch value {
            case .changed: return .repositoryChanged
            case .tooLarge: return .tooLarge
            case .notRepository, .linkedWorktreeGitfile, .unsupportedLayout: return .unsupportedRepository
            case .unavailable: return .unavailable
            }
        }
        if let value = error as? NativeGitSelectedFileObservation.Failure {
            switch value {
            case .changed: return .repositoryChanged
            case .tooLarge: return .tooLarge
            case .unsupportedPath, .unsupportedFile: return .unsupportedRepository
            case .readFailed: return .unavailable
            }
        }
        if let value = error as? NativeGitDiscardOperation.Failure {
            switch value {
            case .staleSelection: return .staleSelection
            case .unsupportedEntry: return .unsupportedRepository
            case .wrongBlob: return .malformedResponse
            case .changed: return .repositoryChanged
            case .unavailable: return .unavailable
            case .publicationUnknown: return .cleanupIncomplete
            }
        }
        if error is GitIndexEntryDelta.Rejection || error is GitIndexMutationExtensions.Rejection ||
            error is NativeGitMutationAttributeObservation.Failure { return .unsupportedRepository }
        return .unavailable
    }
}
