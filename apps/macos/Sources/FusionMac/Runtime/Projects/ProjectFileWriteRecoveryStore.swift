import Darwin
import CryptoKit
import Foundation
import FusionCore

enum ProjectFileWritePostCommitFailure: String, Error, Sendable {
    case finalizationPublication, verifiedRecoveryRetained
}

enum ProjectFileWriteRecoveryStoreError: String, Error, Equatable, Sendable {
    case invalidProfile
    case busy
    case retained
    case changed
    case unsupported
    case descriptorLimit
    case invalidState
    case collision
    case staleCandidate
    case missing
    case wrongType
    case system
}

protocol ProjectFileWriteTransactionIDGenerating: Sendable {
    func nextTransactionID() -> UUID
}

struct ProjectFileWriteRandomTransactionIDGenerator:
    ProjectFileWriteTransactionIDGenerating {
    func nextTransactionID() -> UUID { UUID() }
}

enum ProjectFileWriteRecoveryStoreBoundary: String, CaseIterable, Sendable {
    case classifyProfileBeforeLock
    case classifyLockedState
    case createRecoveryRoot, syncRecoveryRoot, syncAppAfterRecoveryRoot
    case createProfile, syncProfile, syncRecoveryAfterProfile
    case createLock, syncLockFile, syncProfileAfterLock
    case createActive, syncActive, syncProfileAfterActive
    case createBaseline, writeBaseline, syncBaselineFile, syncActiveAfterBaseline
    case createProposal, writeProposal, syncProposalFile, syncActiveAfterProposal
    case createSourceContract, writeSourceContract, syncSourceContractFile
    case syncActiveAfterSourceContract
    case createAnchor, writeAnchor, syncAnchorFile, syncActiveAfterAnchor
    case syncProfileAfterAnchor, syncRecoveryAfterAnchor, syncAppAfterAnchor
    case preflightProjectNamespace
    case createProjectNamespace, syncProjectRoot
    case createNamespaceReady, writeNamespaceReady, syncNamespaceReadyFile
    case syncProjectNamespace
}

enum ProjectFileWriteFinalizationBoundary: String, CaseIterable, Sendable {
    case beforePendingPublication
    case stabilizePublicationPair, retirePublicationTemporary, syncProfileAfterPublicationRetirement, publicationRetirementReadback
    case stabilizeRecord, stabilizeProfile, stabilizationReadback
    case createPendingTemporary, writePendingTemporary, syncPendingTemporary, publishPending
    case syncProfileAfterPending, removePendingPredecessor, syncProfileAfterPendingPredecessor
    case createCompletedTemporary, writeCompletedTemporary, syncCompletedTemporary, publishCompleted
    case syncProfileAfterCompleted, removeCompletedPredecessor, syncProfileAfterCompletedPredecessor
    case removeStage, removeNamespaceReady, removeTransaction
    case removeBaseline, removeProposal, removeSourceContract, removeAnchor, removeStageReady, removeVerified, removeActive
    case syncAfterStageRemoval, syncAfterNamespaceReadyRemoval, syncAfterTransactionRemoval
    case syncAfterBaselineRemoval, syncAfterProposalRemoval, syncAfterSourceContractRemoval
    case syncAfterAnchorRemoval, syncAfterStageReadyRemoval, syncAfterVerifiedRemoval, syncAfterActiveRemoval

}

enum ProjectFileWriteRecoveryInspectionBoundary: Sendable {
    case sourceOpened, transactionOpened, beforeVerifiedResult
}

enum ProjectFileWriteRecoveryStageBoundary: String, CaseIterable, Sendable {
    case descriptorAcquired
    case createStage, writeStage
    case reproduceStageOwnership, reproduceStageACL, reproduceStageXattr
    case reproduceStageMode, reproduceStageFlags, verifyStageReadback
    case syncStageFile, syncProjectNamespaceAfterStage, syncProjectRootAfterStage
    case createStageReady, writeStageReady, syncStageReadyFile
    case syncActiveAfterStageReady, precommitRevalidation, precommitSourceWalk
    case preparedBeforeTransfer
    case commitBeforeAdmission, commitExchangeReturned
    case verifyCommittedEndpoint, verifyDisplacedEndpoint
    case syncCommittedFile, syncDisplacedFile
    case syncSourceParentAfterExchange, syncTransactionAfterExchange
    case syncProjectRootAfterExchange
    case createVerified, writeVerified, syncVerifiedFile, syncActiveAfterVerified
    case verifiedReadback
}

struct ProjectFileWriteRecoveryAttemptInput: Sendable {
    let attemptKey: EditorWriteAttemptKey
    let transactionID: UUID
    let projectRootIdentity: ProjectFileWriteRecoveryIdentityV1
    let sourceIdentity: ProjectFileWriteRecoveryIdentityV1
    let sourceParentIdentity: ProjectFileWriteRecoveryIdentityV1
    let baseline: Data
    let proposal: Data
    let sourceContract: Data

    var attemptID: UUID { attemptKey.attemptID }
}

struct ProjectFileWriteStageReadyPublicationInput: Sendable {
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let anchorLink: ProjectFileWriteRecoveryRecordLinkV1
    let namespaceReadyLink: ProjectFileWriteRecoveryRecordLinkV1
    let project: ProjectFileWriteRecoveryProjectV1
    let stageIdentity: ProjectFileWriteRecoveryIdentityV1
    let stagePayload: ProjectFileWriteRecoveryPayloadLinkV1
    let sourceContractPayload: ProjectFileWriteRecoveryPayloadLinkV1

    fileprivate init(
        transaction: ProjectFileWriteRecoveryTransactionV1,
        slot: ProjectFileWriteRecoverySlotV1,
        anchorLink: ProjectFileWriteRecoveryRecordLinkV1,
        namespaceReadyLink: ProjectFileWriteRecoveryRecordLinkV1,
        project: ProjectFileWriteRecoveryProjectV1,
        stageIdentity: ProjectFileWriteRecoveryIdentityV1,
        stagePayload: ProjectFileWriteRecoveryPayloadLinkV1,
        sourceContractPayload: ProjectFileWriteRecoveryPayloadLinkV1
    ) {
        self.transaction = transaction; self.slot = slot
        self.anchorLink = anchorLink; self.namespaceReadyLink = namespaceReadyLink
        self.project = project; self.stageIdentity = stageIdentity
        self.stagePayload = stagePayload
        self.sourceContractPayload = sourceContractPayload
    }
}

struct ProjectFileWriteVerifiedPublicationInput: Sendable {
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let slot: ProjectFileWriteRecoverySlotV1
    let copies: ProjectFileWriteRecoveryCopiesV1
    let anchorLink: ProjectFileWriteRecoveryRecordLinkV1
    let namespaceReadyLink: ProjectFileWriteRecoveryRecordLinkV1
    let stageReadyLink: ProjectFileWriteRecoveryRecordLinkV1
    let project: ProjectFileWriteRecoveryProjectV1
    let committedIdentity: ProjectFileWriteRecoveryIdentityV1
    let displacedIdentity: ProjectFileWriteRecoveryIdentityV1
    let sourceParentIdentity: ProjectFileWriteRecoveryIdentityV1
    let baselinePayload: ProjectFileWriteRecoveryPayloadLinkV1
    let proposalPayload: ProjectFileWriteRecoveryPayloadLinkV1
    let sourceContractPayload: ProjectFileWriteRecoveryPayloadLinkV1

    fileprivate init(
        transaction: ProjectFileWriteRecoveryTransactionV1,
        slot: ProjectFileWriteRecoverySlotV1,
        copies: ProjectFileWriteRecoveryCopiesV1,
        anchorLink: ProjectFileWriteRecoveryRecordLinkV1,
        namespaceReadyLink: ProjectFileWriteRecoveryRecordLinkV1,
        stageReadyLink: ProjectFileWriteRecoveryRecordLinkV1,
        project: ProjectFileWriteRecoveryProjectV1,
        committedIdentity: ProjectFileWriteRecoveryIdentityV1,
        displacedIdentity: ProjectFileWriteRecoveryIdentityV1,
        sourceParentIdentity: ProjectFileWriteRecoveryIdentityV1,
        baselinePayload: ProjectFileWriteRecoveryPayloadLinkV1,
        proposalPayload: ProjectFileWriteRecoveryPayloadLinkV1,
        sourceContractPayload: ProjectFileWriteRecoveryPayloadLinkV1
    ) {
        self.transaction = transaction; self.slot = slot; self.copies = copies
        self.anchorLink = anchorLink; self.namespaceReadyLink = namespaceReadyLink
        self.stageReadyLink = stageReadyLink; self.project = project
        self.committedIdentity = committedIdentity
        self.displacedIdentity = displacedIdentity
        self.sourceParentIdentity = sourceParentIdentity
        self.baselinePayload = baselinePayload; self.proposalPayload = proposalPayload
        self.sourceContractPayload = sourceContractPayload
    }
}

/// The only bridge from verified filesystem cleanup to operation-owned bytes.
/// No module caller can construct one; a public report is never accepted here.
final class ProjectFileWriteVerifiedCleanupProof: @unchecked Sendable {
    let attemptKey: EditorWriteAttemptKey
    let oldIdentity: ProjectFileWriteRecoveryIdentityV1
    let committedIdentity: ProjectFileWriteRecoveryIdentityV1
    let baseline: ProjectFileWriteRecoveryPayloadLinkV1
    let proposal: ProjectFileWriteRecoveryPayloadLinkV1
    let sourceContractSHA256: String
    private let lock = NSLock()
    private var consumed = false

    fileprivate init(context: ProjectFileWriteArmedRecoveryContext,
                     committed: ProjectFileWriteCommittedEndpointContext) {
        attemptKey = context.input.attemptKey
        oldIdentity = context.input.sourceIdentity
        committedIdentity = committed.committedIdentity
        baseline = context.copies.baseline.payload
        proposal = context.copies.proposal.payload
        sourceContractSHA256 = context.copies.sourceContract.payload.sha256
    }

    func claim(expecting key: EditorWriteAttemptKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !consumed, key == attemptKey else { return false }
        consumed = true
        return true
    }
}

fileprivate struct ProjectFileWriteArmedRecoveryContext {
    let input: ProjectFileWriteRecoveryAttemptInput
    let contract: ProjectFileWriteSourceContract
    let transaction: ProjectFileWriteRecoveryTransactionV1
    let copies: ProjectFileWriteRecoveryCopiesV1
    let baseline: ProjectFileWriteRecoveryObject
    let proposal: ProjectFileWriteRecoveryObject
    let sourceContract: ProjectFileWriteRecoveryObject
    let anchorValue: ProjectFileWriteAnchorV1
    let anchor: ProjectFileWriteRecoveryObject
    let namespaceValue: ProjectFileWriteNamespaceReadyV1
    let namespace: ProjectFileWriteRecoveryObject
    let ancestry: [ProjectFileWriteRecoveryIdentityV1]
}

fileprivate struct ProjectFileWritePreparedStageContext {
    let project: ProjectFileWriteRecoveryProjectV1
    let stage: ProjectFileWriteStageMaterialization
}

fileprivate struct ProjectFileWriteCommittedEndpointContext {
    let committedIdentity: ProjectFileWriteRecoveryIdentityV1
    let displacedIdentity: ProjectFileWriteRecoveryIdentityV1
    let sourceParentIdentity: ProjectFileWriteRecoveryIdentityV1
    let project: ProjectFileWriteRecoveryProjectV1
}

fileprivate struct ProjectFileWriteNamespacePreparation {
    let value: ProjectFileWriteNamespaceReadyV1
    let object: ProjectFileWriteRecoveryObject
}

final class ProjectFileWritePreparedAttempt: @unchecked Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    private let owner: ProjectFileWriteRecoveryArmedOwner
    fileprivate init(
        owner: ProjectFileWriteRecoveryArmedOwner
    ) {
        self.owner = owner
    }
    @discardableResult
    func commit(
        permit: ProjectFileWriteCommitPermit? = nil,
        source: ProjectFileWriteSourceObservation,
        baseline: UnsafeRawBufferPointer,
        proposed: UnsafeRawBufferPointer
    ) throws -> ProjectFileWriteVerifiedCleanupProof {
        try owner.commit(
            preparedAttempt: self,
            permit: permit, source: source,
            baseline: baseline, proposed: proposed)
    }
    func close() { owner.closePrepared() }
    var description: String { "ProjectFileWritePreparedAttempt([redacted])" }
    var debugDescription: String { description }
    deinit { close() }
}

final class ProjectFileWriteRecoveryArmedAttempt: @unchecked Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    let classification: ProjectFileWriteRecoveryProjectClassification
    private let owner: ProjectFileWriteRecoveryArmedOwner

    fileprivate init(
        classification: ProjectFileWriteRecoveryProjectClassification,
        owner: ProjectFileWriteRecoveryArmedOwner
    ) {
        self.classification = classification; self.owner = owner
    }

    func prepareStage() throws -> ProjectFileWritePreparedAttempt {
        try owner.prepareAndTransfer()
    }

    func close() { owner.closeArmed() }
    var description: String { "ProjectFileWriteRecoveryArmedAttempt([redacted])" }
    var debugDescription: String { description }
    deinit { close() }
}

enum ProjectFileWriteRecoveryProjectClassification: Equatable, Sendable {
    case anchoredBeforeProjectMutation
    case unknownProjectNamespaceRetained
    case namespaceReadyPreStage
    case stageUnpublishedRetained
    case stageReadyPreCommit
    case postCommitUnverified
    case mismatchedRetained
    case verifiedNeedsCleanup(prefix: Int)
}

private struct RecoveryAppGraph {
    let baseline: ProjectFileWriteRecoveryObject?
    let proposal: ProjectFileWriteRecoveryObject?
    let sourceContract: ProjectFileWriteRecoveryObject?
    let anchorObject: ProjectFileWriteRecoveryObject?
    let stageReadyObject: ProjectFileWriteRecoveryObject?
    let verifiedObject: ProjectFileWriteRecoveryObject?
    let anchor: ProjectFileWriteAnchorV1?
    let stageReady: ProjectFileWriteRecoveryStageInspection?
    let verified: ProjectFileWriteRecoveryVerifiedInspection?
    /// Zero means project-side cleanup determines prefixes 0...3. Values 4...8
    /// are already determined entirely by the immutable app-root prefix.
    let appCleanupPrefix: Int?
    let fingerprint: Data

    var transaction: ProjectFileWriteRecoveryTransactionV1 {
        verified?.transaction ?? anchor!.transaction
    }

    var expectedRootIdentity: ProjectFileWriteRecoveryIdentityV1 {
        verified?.project.rootIdentity ?? anchor!.project.rootIdentity
    }
}

protocol ProjectFileWriteRecoverySecurityScoping: Sendable {
    func start(_ url: URL) -> Bool
    func stop(_ url: URL)
}

struct ProjectFileWriteRecoveryURLSecurityScoping:
    ProjectFileWriteRecoverySecurityScoping {
    func start(_ url: URL) -> Bool { url.startAccessingSecurityScopedResource() }
    func stop(_ url: URL) { url.stopAccessingSecurityScopedResource() }
}

enum ProjectFileWriteRecoveryStartupClassification: Equatable, Sendable {
    case available
    case busy
    case projectReauthorizationRequired(ProjectFileWriteRecoveryCandidate)
    case unknownRetained
    case unsupportedRetained
    case corruptRetained
    case partialRetained
}

/// Content-free, inert equality for one app-root observation. It neither names
/// a path nor carries a descriptor, scope, bookmark, or mutation authority.
struct ProjectFileWriteRecoveryCandidate: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    fileprivate let fingerprint: Data
    fileprivate let profileID: UUID
    fileprivate let expectedRootIdentity: ProjectFileWriteRecoveryIdentityV1
    fileprivate let storeID: UUID
    fileprivate let owner: RecoveryCandidateOwner
    static func == (left: Self, right: Self) -> Bool {
        left.fingerprint == right.fingerprint && left.profileID == right.profileID
            && left.expectedRootIdentity == right.expectedRootIdentity
            && left.storeID == right.storeID
    }
    var description: String { "ProjectFileWriteRecoveryCandidate([redacted])" }
    var debugDescription: String { description }
}

private final class RecoveryCandidateOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

enum ProjectFileWriteRecoveryProjectBinding: Equatable, Sendable {
    case arming(storeID: UUID, profileID: UUID)
    case recovery(storeID: UUID, profileID: UUID, fingerprint: Data)
}

/// A one-shot callback boundary. The selected URL is accepted only here and is
/// replaced immediately by a scoped, no-follow root descriptor.
final class ProjectFileWriteRecoveryProjectSelectionRequest: @unchecked Sendable {
    private let binding: ProjectFileWriteRecoveryProjectBinding
    private let expectedRootIdentity: ProjectFileWriteRecoveryIdentityV1
    private let scoping: any ProjectFileWriteRecoverySecurityScoping
    private let budget: ProjectResourceBudget
    private let lock = NSLock()
    private var consumed = false

    fileprivate init(
        binding: ProjectFileWriteRecoveryProjectBinding,
        expectedRootIdentity: ProjectFileWriteRecoveryIdentityV1,
        scoping: any ProjectFileWriteRecoverySecurityScoping,
        budget: ProjectResourceBudget
    ) {
        self.binding = binding
        self.expectedRootIdentity = expectedRootIdentity
        self.scoping = scoping
        self.budget = budget
    }

    func selectedProjectFolder(_ url: URL) throws
        -> ProjectFileWriteRecoveryProjectGrant {
        lock.lock()
        guard !consumed else {
            lock.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        consumed = true
        lock.unlock()

        guard scoping.start(url) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        do {
            let root = try RecoveryDescriptor.open(url: url, budget: budget)
            let identity = try ProjectFileWriteRecoveryStore.identity(root.descriptor)
            let identityMatches = ProjectFileWriteRecoveryIdentityContinuity
                .directory(expectedRootIdentity, identity)
            guard identityMatches, identity.kind == .directory,
                  try ProjectFileWriteRecoveryStore.isLocalAPFS(root.descriptor) else {
                root.close()
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            return ProjectFileWriteRecoveryProjectGrant(
                binding: binding, root: root, rootIdentity: identity,
                selectedURL: url, scoping: scoping, budget: budget)
        } catch {
            scoping.stop(url)
            throw error
        }
    }
}

/// Sealed project-volume authority. It never exposes its URL or descriptor and
/// can address only the transaction leaf derived from the bound UUID.
final class ProjectFileWriteRecoveryProjectGrant: @unchecked Sendable {
    private let binding: ProjectFileWriteRecoveryProjectBinding
    let rootIdentity: ProjectFileWriteRecoveryIdentityV1
    private let root: RecoveryDescriptor
    private let selectedURL: URL?
    private let scoping: (any ProjectFileWriteRecoverySecurityScoping)?
    private let budget: ProjectResourceBudget
    private let condition = NSCondition()
    private let lifecycleThreadKey =
        "Fusion.ProjectFileWriteRecoveryProjectGrant.\(UUID().uuidString)"
    private var closeRequested = false
    private var cleanupClaimed = false
    private var cleanupComplete = false
    private var activeUses = 0
    private var namespaceCreated = false
    private var stagePreparationStarted = false
    private var stageContinuationSealed = false
    private var commitStarted = false
    private var classificationConsumed = false

    fileprivate init(
        binding: ProjectFileWriteRecoveryProjectBinding,
        root: RecoveryDescriptor,
        rootIdentity: ProjectFileWriteRecoveryIdentityV1,
        selectedURL: URL,
        scoping: any ProjectFileWriteRecoverySecurityScoping,
        budget: ProjectResourceBudget
    ) {
        self.binding = binding
        self.root = root
        self.rootIdentity = rootIdentity
        self.selectedURL = selectedURL
        self.scoping = scoping
        self.budget = budget
    }

    /// T5's integration path borrows the exact already-selected S1 project
    /// folder. It borrows the tracked live root descriptor and never starts a
    /// second security scope or accepts a second picker result.
    init(
        binding: ProjectFileWriteRecoveryProjectBinding,
        borrowingRootDescriptor descriptor: Int32,
        budget: ProjectResourceBudget
    ) throws {
        let root = RecoveryDescriptor.borrowed(descriptor)
        do {
            let identity = try ProjectFileWriteRecoveryStore.identity(root.descriptor)
            // The selected project is not an app-private recovery directory.
            // Capture its ordinary permissions and retain exact continuity;
            // only our transaction directory and app records require 0700.
            guard ProjectFileWriteRecoveryStore.liveDirectoryIdentityIsValid(identity),
                  identity.owner == UInt64(geteuid()), identity.flags == 0,
                  try ProjectFileWriteRecoveryStore.isLocalAPFS(root.descriptor) else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            self.binding = binding
            self.root = root
            self.rootIdentity = identity
            self.selectedURL = nil
            self.scoping = nil
            self.budget = budget
        } catch {
            root.close()
            throw error
        }
    }

    fileprivate func matches(_ value: ProjectFileWriteRecoveryProjectBinding) -> Bool {
        condition.lock(); defer { condition.unlock() }
        return !closeRequested && binding == value
    }

    fileprivate func preflightAbsent(transactionID: UUID) throws {
        try beginUse(.ordinary)
        defer { finishUse() }
        let leaf = Data(try ProjectFileWriteRecoveryRecordCodec
            .transactionDirectoryLeaf(
                transactionID: transactionID.uuidString.lowercased()).utf8)
        var value = Darwin.stat()
        let result = try ProjectFileWriteRecoveryStore.withName(leaf) {
            Darwin.fstatat(root.descriptor, $0, &value, AT_SYMLINK_NOFOLLOW)
        }
        guard result != 0 else { throw ProjectFileWriteRecoveryStoreError.collision }
        guard errno == ENOENT else { throw ProjectFileWriteRecoveryStore.failure() }
    }

    fileprivate func validateSource(
        contract: ProjectFileWriteSourceContract,
        expectedSource: ProjectFileWriteRecoveryIdentityV1,
        expectedParent: ProjectFileWriteRecoveryIdentityV1,
        baseline: Data
    ) throws -> [ProjectFileWriteRecoveryIdentityV1] {
        try beginUse(.ordinary)
        defer { finishUse() }
        var ancestry = [rootIdentity]
        var parent = try RecoveryDescriptor.duplicateDirectory(
            root.descriptor, budget: budget)
        do {
            for component in contract.path.components.dropLast() {
                let next = try RecoveryDescriptor.openDirectory(
                    parent: parent.descriptor, name: component.bytes, budget: budget)
                let identity = try ProjectFileWriteRecoveryStore.identity(next.descriptor)
                guard ProjectFileWriteRecoveryStore
                        .liveDirectoryIdentityIsValid(identity),
                      identity.device == rootIdentity.device else {
                    next.close()
                    throw ProjectFileWriteRecoveryStoreError.changed
                }
                ancestry.append(identity)
                parent.close()
                parent = next
            }
            guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                    expectedParent,
                    try ProjectFileWriteRecoveryStore.identity(parent.descriptor)) else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            let source = try RecoveryDescriptor.openRegularFile(
                parent: parent.descriptor,
                name: contract.path.components.last!.bytes,
                budget: budget)
            defer { source.close() }
            guard try ProjectFileWriteRecoveryStore.identity(source.descriptor)
                    == expectedSource,
                  try ProjectFileWriteRecoveryStore.readExact(
                    source.descriptor, maximum: 1_048_576) == baseline else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
        } catch {
            parent.close()
            throw error
        }
        parent.close()
        return ancestry
    }

    private func openCurrentRoot() throws -> RecoveryDescriptor {
        if let selectedURL { return try RecoveryDescriptor.open(url: selectedURL, budget: budget) }
        return try RecoveryDescriptor.duplicateDirectory(root.descriptor, budget: budget)
    }

    fileprivate func revalidateRoot(
        expected: ProjectFileWriteRecoveryIdentityV1
    ) throws {
        try beginUse(.ordinary)
        defer { finishUse() }
        let namedRoot = try openCurrentRoot()
        defer { namedRoot.close() }
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(rootIdentity,
            try ProjectFileWriteRecoveryStore.identity(namedRoot.descriptor)) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let actual = try ProjectFileWriteRecoveryStore.identity(root.descriptor)
        guard ProjectFileWriteRecoveryStore.rootIdentityIsCurrent(
                expected: rootIdentity, actual: actual),
              ProjectFileWriteRecoveryStore.rootIdentityIsCurrent(
                expected: expected, actual: actual) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
    }

    fileprivate func createNamespace(
        transaction: ProjectFileWriteRecoveryTransactionV1,
        slot: ProjectFileWriteRecoverySlotV1,
        anchor: ProjectFileWriteRecoveryObject,
        expectedProjectRootIdentity: ProjectFileWriteRecoveryIdentityV1,
        checkpoint: @Sendable (ProjectFileWriteRecoveryStoreBoundary) throws -> Void
    ) throws -> ProjectFileWriteNamespacePreparation {
        try beginUse(.createNamespace)
        defer { finishUse() }

        let transactionLeaf = try ProjectFileWriteRecoveryRecordCodec
            .transactionDirectoryLeaf(transactionID: transaction.transactionID)
        let rawLeaf = Data(transactionLeaf.utf8)
        try checkpoint(.createProjectNamespace)
        let liveRootIdentity = try ProjectFileWriteRecoveryStore
            .identity(root.descriptor)
        guard ProjectFileWriteRecoveryStore.rootIdentityIsCurrent(
                expected: rootIdentity, actual: liveRootIdentity),
              ProjectFileWriteRecoveryStore.rootIdentityIsCurrent(
                expected: expectedProjectRootIdentity,
                actual: liveRootIdentity) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let result = try ProjectFileWriteRecoveryStore.withName(rawLeaf) { pointer in
            try ProjectFileWriteMutationScope.perform({ Darwin.mkdirat(root.descriptor, pointer, 0o700) })
        }
        guard result == 0 else {
            if errno == EEXIST { throw ProjectFileWriteRecoveryStoreError.collision }
            throw ProjectFileWriteRecoveryStore.failure()
        }
        let directory = try RecoveryDescriptor.openDirectory(
            parent: root.descriptor, name: rawLeaf, budget: budget)
        defer { directory.close() }
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fchmod(directory.descriptor, 0o700) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
        let transactionIdentity = try ProjectFileWriteRecoveryStore
            .identity(directory.descriptor)
        guard ProjectFileWriteRecoveryStore
                .privateDirectoryIdentityIsValid(transactionIdentity),
              transactionIdentity.device == rootIdentity.device else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        try checkpoint(.syncProjectRoot)
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(root.descriptor) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
        let currentRootIdentity = try ProjectFileWriteRecoveryStore.identity(root.descriptor)
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                expectedProjectRootIdentity, currentRootIdentity) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let value = ProjectFileWriteNamespaceReadyV1(
            schemaVersion: 1, recordKind: "namespaceReady",
            transaction: transaction, slot: slot,
            recordLinks: ProjectFileWriteNamespaceReadyLinksV1(
                anchor: ProjectFileWriteRecoveryRecordLinkV1(
                    identity: anchor.identity,
                    leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf,
                    sha256: ProjectFileWriteRecoveryStore.sha256(anchor.bytes))),
            project: ProjectFileWriteRecoveryProjectV1(
                rootIdentity: currentRootIdentity,
                transactionDirectoryIdentity: transactionIdentity),
            namespace: ProjectFileWriteRecoveryProjectNamespaceV1(
                namespaceVersion: 1,
                transactionID: transaction.transactionID,
                transactionDirectoryLeaf: transactionLeaf,
                namespaceReadyLeaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf,
                stageLeaf: ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf))
        let bytes = try ProjectFileWriteRecoveryRecordCodec.encode(value)
        let object = try ProjectFileWriteRecoveryStore.writeImmutable(
            parent: directory.descriptor,
            name: Data(ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf.utf8),
            bytes: bytes,
            maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
            budget: budget, checkpoint: checkpoint,
            create: .createNamespaceReady, write: .writeNamespaceReady,
            syncFile: .syncNamespaceReadyFile,
            syncParent: .syncProjectNamespace)
        return ProjectFileWriteNamespacePreparation(value: value, object: object)
    }

    fileprivate func withStagePreparation<T>(_ body: () throws -> T) throws -> T {
        try beginUse(.prepareStage)
        defer { finishUse() }
        return try body()
    }

    fileprivate func withPreparedCommit<T>(_ body: () throws -> T) throws -> T {
        condition.lock()
        guard !closeRequested, stageContinuationSealed, !commitStarted,
              stagePreparationStarted else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        commitStarted = true
        activeUses += 1
        condition.unlock()
        markCurrentThreadLifecycle(entering: true)
        defer { finishUse() }
        return try body()
    }

    fileprivate func withVerifiedCleanup<T>(_ body: () throws -> T) throws -> T {
        condition.lock()
        guard !closeRequested, stageContinuationSealed, commitStarted,
              activeUses == 0 else {
            condition.unlock(); throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        activeUses += 1
        condition.unlock()
        markCurrentThreadLifecycle(entering: true)
        defer { finishUse() }
        return try body()
    }

    /// Authenticates the expected suffix on the project volume. Only the first
    /// three steps mutate it; all later steps require the namespace absent.
    fileprivate func cleanupProjectPrefix(context: ProjectFileWriteArmedRecoveryContext,
        prepared: ProjectFileWritePreparedStageContext, prefix: Int,
        removing: Bool, worker: ProjectFileWriteStageWorker) throws {
        try proveCommitEndpoints(context: context, prepared: prepared,
            exchanged: true, worker: worker, includeStageGraph: false)
        let transactionLeaf = Data(try ProjectFileWriteRecoveryRecordCodec
            .transactionDirectoryLeaf(transactionID: context.transaction.transactionID).utf8)
        guard prefix < 3 else {
            guard try ProjectFileWriteRecoveryStore.optionalIdentity(parent: root.descriptor,
                name: transactionLeaf) == nil else { throw ProjectFileWriteRecoveryStoreError.changed }
            return
        }
        let named = try ProjectFileWriteRecoveryStore.identity(parent: root.descriptor, name: transactionLeaf)
        let transaction = try RecoveryDescriptor.openDirectory(parent: root.descriptor,
            name: transactionLeaf, budget: budget)
        defer { transaction.close() }
        let opened = try ProjectFileWriteRecoveryStore.identity(transaction.descriptor)
        guard named == opened,
              ProjectFileWriteRecoveryIdentityContinuity.directory(prepared.project.transactionDirectoryIdentity, opened) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let stageLeaf = Data(ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf.utf8)
        let namespaceLeaf = Data(ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf.utf8)
        let expected: Set<Data> = prefix == 0 ? [stageLeaf, namespaceLeaf] : prefix == 1 ? [namespaceLeaf] : []
        guard try ProjectFileWriteRecoveryStore.names(transaction.descriptor, maximum: 3, budget: budget) == expected else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        if prefix < 2 {
            guard try ProjectFileWriteRecoveryStore.readObject(parent: transaction.descriptor, name: namespaceLeaf,
                maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount, budget: budget) == context.namespace else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
        }
        if prefix == 0 {
            let stage = try RecoveryDescriptor.openRegularFile(parent: transaction.descriptor, name: stageLeaf, budget: budget)
            defer { stage.close() }
            guard try ProjectFileWriteRecoveryStore.identity(stage.descriptor) == context.input.sourceIdentity,
                  try worker.verifyExisting(descriptor: stage.descriptor, bytes: context.input.baseline,
                    contract: context.contract) == context.input.sourceIdentity,
                  try ProjectFileWriteRecoveryStore.identity(parent: transaction.descriptor, name: stageLeaf) == context.input.sourceIdentity else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
        }
        guard try ProjectFileWriteRecoveryStore.identity(parent: root.descriptor, name: transactionLeaf) == opened else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        guard removing else { return }
        let parent = prefix == 2 ? root.descriptor : transaction.descriptor
        let leaf = prefix == 0 ? stageLeaf : prefix == 1 ? namespaceLeaf : transactionLeaf
        let flags = prefix == 2 ? AT_REMOVEDIR : 0
        guard try ProjectFileWriteRecoveryStore.withName(leaf, { name in
            try performStageMutation { Darwin.unlinkat(parent, name, flags) }
        }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
    }

    fileprivate func syncProjectCleanupParent(context: ProjectFileWriteArmedRecoveryContext,
        prepared: ProjectFileWritePreparedStageContext, removedStep: Int) throws {
        guard removedStep < 3 else {
            guard try performStageMutation({ Darwin.fsync(root.descriptor) }) == 0 else {
                throw ProjectFileWriteRecoveryStore.failure()
            }
            return
        }
        let leaf = Data(try ProjectFileWriteRecoveryRecordCodec
            .transactionDirectoryLeaf(transactionID: context.transaction.transactionID).utf8)
        let transaction = try RecoveryDescriptor.openDirectory(parent: root.descriptor, name: leaf, budget: budget)
        defer { transaction.close() }
        let current = try ProjectFileWriteRecoveryStore.identity(transaction.descriptor)
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(prepared.project.transactionDirectoryIdentity, current),
              try ProjectFileWriteRecoveryStore.identity(parent: root.descriptor, name: leaf) == current else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        guard try performStageMutation({ Darwin.fsync(transaction.descriptor) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
    }

    /// Each stage mutation is serialized against close/invalidation. If close
    /// wins first, the next mutation is refused; if this syscall wins, close
    /// waits for exactly this syscall to return.
    func performStageMutation(_ body: () throws -> Int32) throws -> Int32 {
        condition.lock()
        guard !closeRequested, isCurrentThreadInLifecycle else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        defer { condition.unlock() }
        return try ProjectFileWriteMutationScope.perform(body)
    }

    func performStageWrite(_ body: () throws -> Int) throws -> Int {
        condition.lock()
        guard !closeRequested, isCurrentThreadInLifecycle else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        do {
            let result = try ProjectFileWriteMutationScope.perform(body)
            condition.unlock()
            return result
        } catch {
            condition.unlock()
            throw error
        }
    }

    fileprivate func materializeStage(
        context: ProjectFileWriteArmedRecoveryContext,
        worker: ProjectFileWriteStageWorker,
        checkpoint: @Sendable (ProjectFileWriteRecoveryStageBoundary) throws -> Void
    ) throws -> ProjectFileWritePreparedStageContext {
        let transactionLeaf = Data(try ProjectFileWriteRecoveryRecordCodec
            .transactionDirectoryLeaf(
                transactionID: context.transaction.transactionID).utf8)
        let transactionDirectory = try RecoveryDescriptor.openDirectory(
            parent: root.descriptor, name: transactionLeaf, budget: budget)
        defer { transactionDirectory.close() }
        try checkpoint(.descriptorAcquired)
        let transactionIdentity = try ProjectFileWriteRecoveryStore.identity(
            transactionDirectory.descriptor)
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                context.namespaceValue.project.transactionDirectoryIdentity,
                transactionIdentity),
              ProjectFileWriteRecoveryStore.privateDirectoryIdentityIsValid(
                transactionIdentity) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let namespaceName = Data(
            ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf.utf8)
        let namespace = try ProjectFileWriteRecoveryStore.readObject(
            parent: transactionDirectory.descriptor,
            name: namespaceName,
            maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
            budget: budget)
        guard namespace == context.namespace else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let names = try ProjectFileWriteRecoveryStore.names(
            transactionDirectory.descriptor, maximum: 3, budget: budget)
        guard names == [namespaceName] else {
            throw ProjectFileWriteRecoveryStoreError.collision
        }

        try checkpoint(.createStage)
        condition.lock()
        guard !closeRequested else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        let stage: RecoveryDescriptor
        do {
            stage = try RecoveryDescriptor.createExclusiveFile(
                parent: transactionDirectory.descriptor,
                name: Data(ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf.utf8),
                mode: 0o600,
                budget: budget)
            condition.unlock()
        } catch {
            condition.unlock()
            throw error
        }
        defer { stage.close() }
        try checkpoint(.descriptorAcquired)
        guard try performStageMutation({
            try ProjectFileWriteMutationScope.perform({ Darwin.fchmod(stage.descriptor, 0o600) })
        }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }

        let first = try worker.materialize(
            descriptor: stage.descriptor,
            proposal: context.input.proposal,
            contract: context.contract,
            grant: self,
            checkpoint: checkpoint)

        try checkpoint(.syncStageFile)
        guard try performStageMutation({ try ProjectFileWriteMutationScope.perform({ Darwin.fsync(stage.descriptor) }) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
        try checkpoint(.syncProjectNamespaceAfterStage)
        guard try performStageMutation({
            try ProjectFileWriteMutationScope.perform({ Darwin.fsync(transactionDirectory.descriptor) })
        }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
        try checkpoint(.syncProjectRootAfterStage)
        guard try performStageMutation({ try ProjectFileWriteMutationScope.perform({ Darwin.fsync(root.descriptor) }) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }

        let verifiedIdentity = try worker.verifyExisting(
            descriptor: stage.descriptor,
            bytes: context.input.proposal,
            contract: context.contract)
        guard verifiedIdentity == first.identity else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let currentRoot = try ProjectFileWriteRecoveryStore.identity(root.descriptor)
        let currentTransaction = try ProjectFileWriteRecoveryStore.identity(
            transactionDirectory.descriptor)
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                context.namespaceValue.project.rootIdentity, currentRoot),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                context.namespaceValue.project.transactionDirectoryIdentity,
                currentTransaction) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        return ProjectFileWritePreparedStageContext(
            project: ProjectFileWriteRecoveryProjectV1(
                rootIdentity: currentRoot,
                transactionDirectoryIdentity: currentTransaction),
            stage: ProjectFileWriteStageMaterialization(
                identity: verifiedIdentity,
                payload: first.payload))
    }

    fileprivate func validatePreparedPublication(
        context: ProjectFileWriteArmedRecoveryContext,
        prepared: ProjectFileWritePreparedStageContext,
        worker: ProjectFileWriteStageWorker,
        checkpoint: @Sendable (ProjectFileWriteRecoveryStageBoundary) throws -> Void
    ) throws {
        try validatePreparedProjectGraph(
            rootDescriptor: root.descriptor,
            context: context,
            prepared: prepared,
            worker: worker,
            checkpoint: checkpoint)
    }

    fileprivate func validatePrecommit(
        context: ProjectFileWriteArmedRecoveryContext,
        prepared: ProjectFileWritePreparedStageContext,
        worker: ProjectFileWriteStageWorker,
        checkpoint: @Sendable (ProjectFileWriteRecoveryStageBoundary) throws -> Void
    ) throws {
        // Authenticate the durable project record and stage first. The raw
        // named-root-to-source walk below remains the final filesystem proof.
        try validatePreparedProjectGraph(
            rootDescriptor: root.descriptor,
            context: context,
            prepared: prepared,
            worker: worker,
            checkpoint: checkpoint)

        let reopenedRoot = try openCurrentRoot()
        defer { reopenedRoot.close() }
        try checkpoint(.descriptorAcquired)
        let liveHeldRoot = try ProjectFileWriteRecoveryStore.identity(root.descriptor)
        let liveNamedRoot = try ProjectFileWriteRecoveryStore.identity(
            reopenedRoot.descriptor)
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                rootIdentity, liveHeldRoot),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                rootIdentity, liveNamedRoot),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                liveHeldRoot, liveNamedRoot),
              context.ancestry.count
                == context.contract.path.components.dropLast().count + 1 else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }


        var parent = try RecoveryDescriptor.duplicateDirectory(
            reopenedRoot.descriptor, budget: budget)
        defer { parent.close() }
        try checkpoint(.descriptorAcquired)
        // The duplicate is now the exact opened root. Releasing the redundant
        // named-root descriptor keeps the T4 peak at seven beyond the grant.
        reopenedRoot.close()
        try checkpoint(.precommitSourceWalk)
        for (index, component) in context.contract.path.components
            .dropLast().enumerated() {
            let named = try ProjectFileWriteRecoveryStore.identity(
                parent: parent.descriptor, name: component.bytes)
            let next = try RecoveryDescriptor.openDirectory(
                parent: parent.descriptor, name: component.bytes, budget: budget)
            try checkpoint(.descriptorAcquired)
            let opened = try ProjectFileWriteRecoveryStore.identity(next.descriptor)
            guard ProjectFileWriteRecoveryIdentityContinuity.directory(named, opened),
                  ProjectFileWriteRecoveryIdentityContinuity.directory(
                    context.ancestry[index + 1], opened) else {
                next.close()
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            parent.close(); parent = next
        }
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                context.input.sourceParentIdentity,
                try ProjectFileWriteRecoveryStore.identity(parent.descriptor)) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let sourceLeaf = context.contract.path.components.last!.bytes
        let namedSource = try ProjectFileWriteRecoveryStore.identity(
            parent: parent.descriptor, name: sourceLeaf)
        let source = try RecoveryDescriptor.openRegularFile(
            parent: parent.descriptor, name: sourceLeaf, budget: budget)
        defer { source.close() }
        try checkpoint(.descriptorAcquired)
        let openedSource = try ProjectFileWriteRecoveryStore.identity(source.descriptor)
        guard namedSource == openedSource,
              openedSource == context.input.sourceIdentity,
              try worker.verifyExisting(
                descriptor: source.descriptor,
                bytes: context.input.baseline,
                contract: context.contract) == context.input.sourceIdentity else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
    }

    fileprivate func proveCommitEndpoints(
        context: ProjectFileWriteArmedRecoveryContext,
        prepared: ProjectFileWritePreparedStageContext,
        exchanged: Bool,
        worker: ProjectFileWriteStageWorker,
        includeStageGraph: Bool = true
    ) throws {
        // Authenticate the durable project record and stage first. The raw
        // named-root-to-source walk below remains the final filesystem proof.
        let checkpoint: @Sendable (ProjectFileWriteRecoveryStageBoundary) throws -> Void = { _ in }
        if includeStageGraph {
        try validatePreparedProjectGraph(
            rootDescriptor: root.descriptor,
            context: context,
            prepared: prepared,
            worker: worker,
            checkpoint: checkpoint,
            exchanged: exchanged)
        }

        let reopenedRoot = try openCurrentRoot()
        defer { reopenedRoot.close() }
        try checkpoint(.descriptorAcquired)
        let liveHeldRoot = try ProjectFileWriteRecoveryStore.identity(root.descriptor)
        let liveNamedRoot = try ProjectFileWriteRecoveryStore.identity(
            reopenedRoot.descriptor)
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                rootIdentity, liveHeldRoot),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                rootIdentity, liveNamedRoot),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                liveHeldRoot, liveNamedRoot),
              context.ancestry.count
                == context.contract.path.components.dropLast().count + 1 else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }


        var parent = try RecoveryDescriptor.duplicateDirectory(
            reopenedRoot.descriptor, budget: budget)
        defer { parent.close() }
        try checkpoint(.descriptorAcquired)
        // The duplicate is now the exact opened root. Releasing the redundant
        // named-root descriptor keeps the T4 peak at seven beyond the grant.
        reopenedRoot.close()
        try checkpoint(.precommitSourceWalk)
        for (index, component) in context.contract.path.components
            .dropLast().enumerated() {
            let named = try ProjectFileWriteRecoveryStore.identity(
                parent: parent.descriptor, name: component.bytes)
            let next = try RecoveryDescriptor.openDirectory(
                parent: parent.descriptor, name: component.bytes, budget: budget)
            try checkpoint(.descriptorAcquired)
            let opened = try ProjectFileWriteRecoveryStore.identity(next.descriptor)
            guard ProjectFileWriteRecoveryIdentityContinuity.directory(named, opened),
                  ProjectFileWriteRecoveryIdentityContinuity.directory(
                    context.ancestry[index + 1], opened) else {
                next.close()
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            parent.close(); parent = next
        }
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                context.input.sourceParentIdentity,
                try ProjectFileWriteRecoveryStore.identity(parent.descriptor)) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let sourceLeaf = context.contract.path.components.last!.bytes
        let expectedSourceIdentity = exchanged ? prepared.stage.identity : context.input.sourceIdentity
        let expectedSourceBytes = exchanged ? context.input.proposal : context.input.baseline
        let namedSource = try ProjectFileWriteRecoveryStore.identity(
            parent: parent.descriptor, name: sourceLeaf)
        let source = try RecoveryDescriptor.openRegularFile(
            parent: parent.descriptor, name: sourceLeaf, budget: budget)
        defer { source.close() }
        try checkpoint(.descriptorAcquired)
        let openedSource = try ProjectFileWriteRecoveryStore.identity(source.descriptor)
        guard namedSource == openedSource,
              openedSource == expectedSourceIdentity,
              try worker.verifyExisting(
                descriptor: source.descriptor,
                bytes: expectedSourceBytes,
                contract: context.contract) == expectedSourceIdentity,
              try ProjectFileWriteRecoveryStore.identity(parent: parent.descriptor, name: sourceLeaf) == expectedSourceIdentity else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
    }

    fileprivate func commitPreparedStage(
        context: ProjectFileWriteArmedRecoveryContext,
        prepared: ProjectFileWritePreparedStageContext,
        preparedAttempt: ProjectFileWritePreparedAttempt,
        admission: (
            _ prepared: ProjectFileWritePreparedAttempt,
            _ exchangeAndVerify: () throws -> Void
        ) throws -> Void,
        worker: ProjectFileWriteStageWorker,
        exchanger: any ProjectFileWriteDescriptorExchanging,
        validateRecoveryGraph: () throws -> Void,
        checkpoint: @Sendable (ProjectFileWriteRecoveryStageBoundary) throws -> Void
    ) throws -> ProjectFileWriteCommittedEndpointContext {
        try withPreparedCommit {
            let transactionLeaf = Data(try ProjectFileWriteRecoveryRecordCodec
                .transactionDirectoryLeaf(
                    transactionID: context.transaction.transactionID).utf8)
            let transaction = try RecoveryDescriptor.openDirectory(
                parent: root.descriptor, name: transactionLeaf, budget: budget)
            defer { transaction.close() }
            try checkpoint(.descriptorAcquired)
            guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                    prepared.project.transactionDirectoryIdentity,
                    try ProjectFileWriteRecoveryStore.identity(transaction.descriptor)) else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }

            var sourceParent = try RecoveryDescriptor.duplicateDirectory(
                root.descriptor, budget: budget)
            defer { sourceParent.close() }
            try checkpoint(.descriptorAcquired)
            for (index, component) in context.contract.path.components
                .dropLast().enumerated() {
                let named = try ProjectFileWriteRecoveryStore.identity(
                    parent: sourceParent.descriptor, name: component.bytes)
                let next = try RecoveryDescriptor.openDirectory(
                    parent: sourceParent.descriptor,
                    name: component.bytes,
                    budget: budget)
                try checkpoint(.descriptorAcquired)
                let opened = try ProjectFileWriteRecoveryStore.identity(next.descriptor)
                guard ProjectFileWriteRecoveryIdentityContinuity.directory(named, opened),
                      ProjectFileWriteRecoveryIdentityContinuity.directory(
                        context.ancestry[index + 1], opened) else {
                    next.close()
                    throw ProjectFileWriteRecoveryStoreError.changed
                }
                sourceParent.close(); sourceParent = next
            }
            let parentIdentity = try ProjectFileWriteRecoveryStore.identity(
                sourceParent.descriptor)
            guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                    context.input.sourceParentIdentity, parentIdentity) else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            let sourceLeaf = context.contract.path.components.last!.bytes
            let stageLeaf = Data(ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf.utf8)

            try authenticateEndpoint(
                parent: sourceParent.descriptor, leaf: sourceLeaf,
                expectedIdentity: context.input.sourceIdentity,
                bytes: context.input.baseline,
                contract: context.contract, worker: worker)
            try authenticateEndpoint(
                parent: transaction.descriptor, leaf: stageLeaf,
                expectedIdentity: prepared.stage.identity,
                bytes: context.input.proposal,
                contract: context.contract, worker: worker)

            try checkpoint(.commitBeforeAdmission)
            try validateRecoveryGraph()
            try proveCommitEndpoints(context: context, prepared: prepared, exchanged: false, worker: worker)
            // Final raw-name proof is still pre-gate. Once admission succeeds,
            // the exchange syscall is the first and only operation in the
            // source -> service -> S1c critical section.
            let sourceIdentity = try ProjectFileWriteRecoveryStore.identity(
                parent: sourceParent.descriptor, name: sourceLeaf)
            let stageIdentity = try ProjectFileWriteRecoveryStore.identity(
                parent: transaction.descriptor, name: stageLeaf)
            guard sourceIdentity == context.input.sourceIdentity,
                  stageIdentity == prepared.stage.identity else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            try admission(preparedAttempt) {
                try exchanger.exchange(
                    sourceParent: sourceParent.descriptor,
                    sourceLeaf: sourceLeaf,
                    transactionDirectory: transaction.descriptor,
                    stageLeaf: stageLeaf)
            }
            try checkpoint(.commitExchangeReturned)

            try checkpoint(.verifyCommittedEndpoint)
            let committed = try authenticateAndSyncEndpoint(
                parent: sourceParent.descriptor, leaf: sourceLeaf,
                expectedIdentity: prepared.stage.identity,
                bytes: context.input.proposal,
                contract: context.contract, worker: worker,
                syncBoundary: .syncCommittedFile, checkpoint: checkpoint)
            try checkpoint(.verifyDisplacedEndpoint)
            let displaced = try authenticateAndSyncEndpoint(
                parent: transaction.descriptor, leaf: stageLeaf,
                expectedIdentity: context.input.sourceIdentity,
                bytes: context.input.baseline,
                contract: context.contract, worker: worker,
                syncBoundary: .syncDisplacedFile, checkpoint: checkpoint)

            try checkpoint(.syncSourceParentAfterExchange)
            guard try performStageMutation({ try ProjectFileWriteMutationScope.perform({ Darwin.fsync(sourceParent.descriptor) }) }) == 0
            else { throw ProjectFileWriteRecoveryStore.failure() }
            try checkpoint(.syncTransactionAfterExchange)
            guard try performStageMutation({ try ProjectFileWriteMutationScope.perform({ Darwin.fsync(transaction.descriptor) }) }) == 0
            else { throw ProjectFileWriteRecoveryStore.failure() }
            try checkpoint(.syncProjectRootAfterExchange)
            guard try performStageMutation({ try ProjectFileWriteMutationScope.perform({ Darwin.fsync(root.descriptor) }) }) == 0
            else { throw ProjectFileWriteRecoveryStore.failure() }

            let currentParent = try ProjectFileWriteRecoveryStore.identity(
                sourceParent.descriptor)
            let currentTransaction = try ProjectFileWriteRecoveryStore.identity(
                transaction.descriptor)
            let currentRoot = try ProjectFileWriteRecoveryStore.identity(root.descriptor)
            guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                    parentIdentity, currentParent),
                  ProjectFileWriteRecoveryIdentityContinuity.directory(
                    prepared.project.transactionDirectoryIdentity, currentTransaction),
                  ProjectFileWriteRecoveryIdentityContinuity.directory(
                    prepared.project.rootIdentity, currentRoot),
                  try ProjectFileWriteRecoveryStore.identity(
                    parent: sourceParent.descriptor, name: sourceLeaf) == committed,
                  try ProjectFileWriteRecoveryStore.identity(
                    parent: transaction.descriptor, name: stageLeaf) == displaced else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            try proveCommitEndpoints(context: context, prepared: prepared, exchanged: true, worker: worker)
            return ProjectFileWriteCommittedEndpointContext(
                committedIdentity: committed,
                displacedIdentity: displaced,
                sourceParentIdentity: currentParent,
                project: ProjectFileWriteRecoveryProjectV1(
                    rootIdentity: currentRoot,
                    transactionDirectoryIdentity: currentTransaction))
        }
    }

    private func authenticateEndpoint(
        parent: Int32,
        leaf: Data,
        expectedIdentity: ProjectFileWriteRecoveryIdentityV1,
        bytes: Data,
        contract: ProjectFileWriteSourceContract,
        worker: ProjectFileWriteStageWorker
    ) throws {
        let named = try ProjectFileWriteRecoveryStore.identity(parent: parent, name: leaf)
        let opened = try RecoveryDescriptor.openRegularFile(
            parent: parent, name: leaf, budget: budget)
        defer { opened.close() }
        let identity = try ProjectFileWriteRecoveryStore.identity(opened.descriptor)
        guard named == identity, identity == expectedIdentity,
              try worker.verifyExisting(
                descriptor: opened.descriptor,
                bytes: bytes,
                contract: contract) == expectedIdentity else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
    }

    private func authenticateAndSyncEndpoint(
        parent: Int32,
        leaf: Data,
        expectedIdentity: ProjectFileWriteRecoveryIdentityV1,
        bytes: Data,
        contract: ProjectFileWriteSourceContract,
        worker: ProjectFileWriteStageWorker,
        syncBoundary: ProjectFileWriteRecoveryStageBoundary,
        checkpoint: @Sendable (ProjectFileWriteRecoveryStageBoundary) throws -> Void
    ) throws -> ProjectFileWriteRecoveryIdentityV1 {
        let named = try ProjectFileWriteRecoveryStore.identity(parent: parent, name: leaf)
        let opened = try RecoveryDescriptor.openRegularFile(
            parent: parent, name: leaf, budget: budget)
        defer { opened.close() }
        try checkpoint(.descriptorAcquired)
        let identity = try ProjectFileWriteRecoveryStore.identity(opened.descriptor)
        guard named == identity, identity == expectedIdentity,
              try worker.verifyExisting(
                descriptor: opened.descriptor,
                bytes: bytes,
                contract: contract) == expectedIdentity else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        try checkpoint(syncBoundary)
        guard try performStageMutation({ try ProjectFileWriteMutationScope.perform({ Darwin.fsync(opened.descriptor) }) }) == 0,
              try worker.verifyExisting(
                descriptor: opened.descriptor,
                bytes: bytes,
                contract: contract) == expectedIdentity,
              try ProjectFileWriteRecoveryStore.identity(
                parent: parent, name: leaf) == expectedIdentity else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        return identity
    }

    private func validatePreparedProjectGraph(
        rootDescriptor: Int32,
        context: ProjectFileWriteArmedRecoveryContext,
        prepared: ProjectFileWritePreparedStageContext,
        worker: ProjectFileWriteStageWorker,
        checkpoint: @Sendable (ProjectFileWriteRecoveryStageBoundary) throws -> Void,
        exchanged: Bool = false
    ) throws {
        let transactionLeaf = Data(try ProjectFileWriteRecoveryRecordCodec
            .transactionDirectoryLeaf(
                transactionID: context.transaction.transactionID).utf8)
        let transaction = try RecoveryDescriptor.openDirectory(
            parent: rootDescriptor, name: transactionLeaf, budget: budget)
        defer { transaction.close() }
        try checkpoint(.descriptorAcquired)
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                try ProjectFileWriteRecoveryStore.identity(parent: rootDescriptor, name: transactionLeaf),
                try ProjectFileWriteRecoveryStore.identity(transaction.descriptor)),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                prepared.project.transactionDirectoryIdentity,
                try ProjectFileWriteRecoveryStore.identity(transaction.descriptor)) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let namespaceLeaf = Data(
            ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf.utf8)
        let expectedStageIdentity = exchanged ? context.input.sourceIdentity : prepared.stage.identity
        let expectedStageBytes = exchanged ? context.input.baseline : context.input.proposal
        let stageLeaf = Data(ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf.utf8)
        guard try ProjectFileWriteRecoveryStore.names(
                transaction.descriptor, maximum: 3, budget: budget)
                == Set([namespaceLeaf, stageLeaf]),
              try ProjectFileWriteRecoveryStore.readObject(
                parent: transaction.descriptor,
                name: namespaceLeaf,
                maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
                budget: budget) == context.namespace else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let namedStage = try ProjectFileWriteRecoveryStore.identity(
            parent: transaction.descriptor, name: stageLeaf)
        let stage = try RecoveryDescriptor.openRegularFile(
            parent: transaction.descriptor, name: stageLeaf, budget: budget)
        defer { stage.close() }
        try checkpoint(.descriptorAcquired)
        let openedStage = try ProjectFileWriteRecoveryStore.identity(stage.descriptor)
        guard namedStage == openedStage, openedStage == expectedStageIdentity,
              try worker.verifyExisting(
                descriptor: stage.descriptor,
                bytes: expectedStageBytes,
                contract: context.contract) == expectedStageIdentity,
              try ProjectFileWriteRecoveryStore.identity(parent: transaction.descriptor, name: stageLeaf) == expectedStageIdentity,
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                prepared.project.transactionDirectoryIdentity,
                try ProjectFileWriteRecoveryStore.identity(parent: rootDescriptor, name: transactionLeaf)) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
    }

    fileprivate func classify(graph: RecoveryAppGraph,
        inspectionCheckpoint: @Sendable (ProjectFileWriteRecoveryInspectionBoundary) throws -> Void) throws
        -> ProjectFileWriteRecoveryProjectClassification {
        try beginUse(.classify)
        defer { finishUse() }
        let liveRootIdentity = try ProjectFileWriteRecoveryStore
            .identity(root.descriptor)
        guard ProjectFileWriteRecoveryStore.rootIdentityIsCurrent(
                expected: rootIdentity, actual: liveRootIdentity),
              ProjectFileWriteRecoveryStore.rootIdentityIsCurrent(
                expected: graph.expectedRootIdentity,
                actual: liveRootIdentity) else {
            throw ProjectFileWriteRecoveryStoreError.staleCandidate
        }
        let transactionLeaf = try ProjectFileWriteRecoveryRecordCodec
            .transactionDirectoryLeaf(
                transactionID: graph.transaction.transactionID)
        if let verified = graph.verified {
            do {
                return try classifyVerified(graph: graph, verified: verified, transactionLeaf: transactionLeaf,
                    inspectionCheckpoint: inspectionCheckpoint)
            } catch { return .mismatchedRetained }
        }
        guard let anchor = graph.anchor,
              let baseline = graph.baseline,
              let proposal = graph.proposal,
              let sourceContract = graph.sourceContract,
              let anchorObject = graph.anchorObject else {
            return .mismatchedRetained
        }
        let directoryValue: RecoveryDescriptor?
        do {
            directoryValue = try RecoveryDescriptor.openOptionalDirectory(
                parent: root.descriptor, name: Data(transactionLeaf.utf8),
                budget: budget)
        } catch {
            return .unknownProjectNamespaceRetained
        }
        guard let directory = directoryValue else {
            return .anchoredBeforeProjectMutation
        }
        defer { directory.close() }
        let directoryIdentity = try ProjectFileWriteRecoveryStore.identity(directory.descriptor)
        guard ProjectFileWriteRecoveryStore
                .privateDirectoryIdentityIsValid(directoryIdentity),
              directoryIdentity.device == rootIdentity.device else {
            return .unknownProjectNamespaceRetained
        }
        let names: Set<Data>
        do {
            names = try ProjectFileWriteRecoveryStore.names(
                directory.descriptor, maximum: 3, budget: budget)
        } catch {
            return .unknownProjectNamespaceRetained
        }
        let namespaceLeaf = Data(ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf.utf8)
        let stageLeaf = Data(ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf.utf8)
        guard names.isSubset(of: [namespaceLeaf, stageLeaf]),
              names.contains(namespaceLeaf) else {
            return .unknownProjectNamespaceRetained
        }
        let namespaceObject: ProjectFileWriteRecoveryObject
        do {
            namespaceObject = try ProjectFileWriteRecoveryStore.readObject(
                parent: directory.descriptor, name: namespaceLeaf,
                maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
                budget: budget)
            let objects = ProjectFileWriteRecoveryGraphObjects(
                baseline: baseline, proposal: proposal,
                sourceContract: sourceContract,
                anchor: anchorObject, namespaceReady: namespaceObject,
                stageReady: nil, verified: nil)
            guard try ProjectFileWriteRecoveryRecordCodec.classifyGraph(objects)
                    == .namespaceReadyPreStage else {
                return .mismatchedRetained
            }
            let namespace = try ProjectFileWriteRecoveryRecordCodec
                .decodeNamespaceReady(namespaceObject.bytes)
            guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                    namespace.project.transactionDirectoryIdentity,
                    directoryIdentity) else {
                return .mismatchedRetained
            }
        } catch {
            return .mismatchedRetained
        }
        if graph.stageReadyObject == nil {
            return names.contains(stageLeaf)
                ? .stageUnpublishedRetained : .namespaceReadyPreStage
        }
        guard names.contains(stageLeaf) else { return .mismatchedRetained }
        do {
            guard let stageReadyObject = graph.stageReadyObject,
                  let stageReady = graph.stageReady else {
                return .mismatchedRetained
            }
            let classification = try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
                ProjectFileWriteRecoveryGraphObjects(
                    baseline: baseline, proposal: proposal,
                    sourceContract: sourceContract,
                    anchor: anchorObject, namespaceReady: namespaceObject,
                    stageReady: stageReadyObject, verified: nil))
            guard classification == .stageReadyPreCommit else {
                return .mismatchedRetained
            }
            let stageObject = try ProjectFileWriteRecoveryStore.readPayloadObject(
                parent: directory.descriptor, name: stageLeaf,
                maximum: 1_048_576, budget: budget)
            let contract = try ProjectFileWriteSourceContractCodec.decode(
                sourceContract.bytes)
            let sourceIsBaseline = try sourceMatches(
                contract: contract, expectedIdentity: anchor.source.originalIdentity,
                payload: anchor.copies.baseline.payload,
                expectedParent: anchor.source.parentIdentity)
            let sourceIsProposal = try sourceMatches(
                contract: contract, expectedIdentity: stageReady.stageIdentity,
                payload: stageReady.stagePayload,
                expectedParent: anchor.source.parentIdentity)
            let stageIsProposal = ProjectFileWriteRecoveryStore.matches(
                stageObject, identity: stageReady.stageIdentity,
                payload: stageReady.stagePayload)
            let stageIsBaseline = ProjectFileWriteRecoveryStore.matches(
                stageObject, identity: anchor.source.originalIdentity,
                payload: anchor.copies.baseline.payload)
            if sourceIsBaseline && stageIsProposal { return .stageReadyPreCommit }
            if sourceIsProposal && stageIsBaseline { return .postCommitUnverified }
            return .mismatchedRetained
        } catch {
            return .mismatchedRetained
        }
    }

    private func classifyVerified(
        graph: RecoveryAppGraph,
        verified: ProjectFileWriteRecoveryVerifiedInspection,
        transactionLeaf: String,
        inspectionCheckpoint: @Sendable (ProjectFileWriteRecoveryInspectionBoundary) throws -> Void
    ) throws -> ProjectFileWriteRecoveryProjectClassification {
        guard let appPrefix = graph.appCleanupPrefix else {
            return .mismatchedRetained
        }
        if let sourceContract = graph.sourceContract {
            let contract = try ProjectFileWriteSourceContractCodec.decode(
                sourceContract.bytes)
            guard try sourceMatches(
                contract: contract, expectedIdentity: verified.committed.identity,
                payload: verified.committed.payload,
                expectedParent: verified.sourceParentIdentity,
                expectedBytes: graph.proposal?.bytes,
                inspectionCheckpoint: inspectionCheckpoint) else {
                return .mismatchedRetained
            }
        }
        let rawTransactionLeaf = Data(transactionLeaf.utf8)
        let directoryValue: RecoveryDescriptor?
        do {
            directoryValue = try RecoveryDescriptor.openOptionalDirectory(
                parent: root.descriptor, name: rawTransactionLeaf, budget: budget)
        } catch {
            return .unknownProjectNamespaceRetained
        }
        guard let directory = directoryValue else {
            return appPrefix == 0
                ? .verifiedNeedsCleanup(prefix: 3)
                : .verifiedNeedsCleanup(prefix: appPrefix)
        }
        defer { directory.close() }
        try inspectionCheckpoint(.transactionOpened)
        guard appPrefix == 0,
              ProjectFileWriteRecoveryStore.privateDirectoryIdentityIsValid(
                try ProjectFileWriteRecoveryStore.identity(directory.descriptor)),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                verified.project.transactionDirectoryIdentity,
                try ProjectFileWriteRecoveryStore.identity(directory.descriptor)) else {
            return .mismatchedRetained
        }
        let names = try ProjectFileWriteRecoveryStore.names(
            directory.descriptor, maximum: 3, budget: budget)
        let namespaceLeaf = Data(
            ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf.utf8)
        let stageLeaf = Data(ProjectFileWriteRecoveryRecordCodec.preparedStageLeaf.utf8)
        guard names.isSubset(of: [namespaceLeaf, stageLeaf]) else {
            return .mismatchedRetained
        }
        func finish(_ prefix: Int) throws -> ProjectFileWriteRecoveryProjectClassification {
            try inspectionCheckpoint(.beforeVerifiedResult)
            guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                    verified.project.transactionDirectoryIdentity,
                    try ProjectFileWriteRecoveryStore.identity(parent: root.descriptor, name: rawTransactionLeaf)),
                  try ProjectFileWriteRecoveryStore.names(directory.descriptor, maximum: 3, budget: budget) == names else {
                return .mismatchedRetained
            }
            if names.contains(namespaceLeaf) {
                let namespace = try ProjectFileWriteRecoveryStore.readObject(parent: directory.descriptor,
                    name: namespaceLeaf, maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount, budget: budget)
                guard ProjectFileWriteRecoveryStore.matches(namespace, link: verified.namespaceReadyLink) else { return .mismatchedRetained }
            }
            if names.contains(stageLeaf) {
                guard let sourceContract = graph.sourceContract else { return .mismatchedRetained }
                let contract = try ProjectFileWriteSourceContractCodec.decode(sourceContract.bytes)
                guard try verifiedStageMatches(parent: directory.descriptor, leaf: stageLeaf,
                    verified: verified, contract: contract, expectedBytes: graph.baseline?.bytes) else { return .mismatchedRetained }
            }
            if let sourceContract = graph.sourceContract {
                let contract = try ProjectFileWriteSourceContractCodec.decode(sourceContract.bytes)
                guard try sourceMatches(contract: contract, expectedIdentity: verified.committed.identity,
                    payload: verified.committed.payload, expectedParent: verified.sourceParentIdentity,
                    expectedBytes: graph.proposal?.bytes) else {
                    return .mismatchedRetained
                }
            }
            return .verifiedNeedsCleanup(prefix: prefix)
        }
        switch (names.contains(stageLeaf), names.contains(namespaceLeaf)) {
        case (true, true):
            let namespace = try ProjectFileWriteRecoveryStore.readObject(
                parent: directory.descriptor, name: namespaceLeaf,
                maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
                budget: budget)
            guard ProjectFileWriteRecoveryStore.matches(
                    namespace, link: verified.namespaceReadyLink) else {
                return .mismatchedRetained
            }
            return try finish(0)
        case (false, true):
            let namespace = try ProjectFileWriteRecoveryStore.readObject(
                parent: directory.descriptor, name: namespaceLeaf,
                maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
                budget: budget)
            return ProjectFileWriteRecoveryStore.matches(
                namespace, link: verified.namespaceReadyLink)
                ? try finish(1) : .mismatchedRetained
        case (false, false):
            return try finish(2)
        case (true, false):
            return .mismatchedRetained
        }
    }

    private func verifiedStageMatches(
        parent: Int32,
        leaf: Data,
        verified: ProjectFileWriteRecoveryVerifiedInspection,
        contract: ProjectFileWriteSourceContract,
        expectedBytes: Data?
    ) throws -> Bool {
        let named = try ProjectFileWriteRecoveryStore.identity(parent: parent, name: leaf)
        let stage = try RecoveryDescriptor.openRegularFile(parent: parent, name: leaf, budget: budget)
        defer { stage.close() }
        let object: ProjectFileWriteRecoveryObject
        if let expectedBytes {
            // Share the authenticated retained baseline instead of allocating
            // another 1 MiB endpoint buffer before the bounded verifier.
            object = ProjectFileWriteRecoveryObject(
                identity: try ProjectFileWriteRecoveryStore.identity(stage.descriptor), bytes: expectedBytes)
        } else {
            object = try ProjectFileWriteRecoveryStore.readPayloadObject(
                descriptor: stage.descriptor, maximum: 1_048_576)
        }
        guard named == object.identity,
              ProjectFileWriteRecoveryStore.matches(object, identity: verified.stageIdentity,
                payload: verified.stagePayload),
              try ProjectFileWriteStageWorker().verifyExisting(
                descriptor: stage.descriptor, bytes: object.bytes, contract: contract) == verified.stageIdentity else {
            return false
        }
        return try ProjectFileWriteRecoveryStore.identity(parent: parent, name: leaf) == object.identity
    }

    private func sourceMatches(
        contract: ProjectFileWriteSourceContract,
        expectedIdentity: ProjectFileWriteRecoveryIdentityV1,
        payload: ProjectFileWriteRecoveryPayloadLinkV1,
        expectedParent: ProjectFileWriteRecoveryIdentityV1,
        expectedBytes: Data? = nil,
        inspectionCheckpoint: @Sendable (ProjectFileWriteRecoveryInspectionBoundary) throws -> Void = { _ in }
    ) throws -> Bool {
        var parent = try RecoveryDescriptor.duplicateDirectory(
            root.descriptor, budget: budget)
        defer { parent.close() }
        var ancestry = [ProjectFileWriteRecoveryIdentityV1]()
        for component in contract.path.components.dropLast() {
            let next = try RecoveryDescriptor.openDirectory(
                parent: parent.descriptor, name: component.bytes, budget: budget)
            guard ProjectFileWriteRecoveryStore.liveDirectoryIdentityIsValid(
                    try ProjectFileWriteRecoveryStore.identity(next.descriptor)),
                  try ProjectFileWriteRecoveryStore.identity(next.descriptor).device
                    == rootIdentity.device else {
                next.close(); return false
            }
            ancestry.append(try ProjectFileWriteRecoveryStore.identity(next.descriptor))
            parent.close(); parent = next
        }
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                expectedParent,
                try ProjectFileWriteRecoveryStore.identity(parent.descriptor)) else {
            return false
        }
        let source = try RecoveryDescriptor.openRegularFile(
            parent: parent.descriptor,
            name: contract.path.components.last!.bytes, budget: budget)
        defer { source.close() }
        try inspectionCheckpoint(.sourceOpened)
        let object: ProjectFileWriteRecoveryObject
        if let expectedBytes {
            object = ProjectFileWriteRecoveryObject(
                identity: try ProjectFileWriteRecoveryStore.identity(source.descriptor), bytes: expectedBytes)
        } else {
            object = try ProjectFileWriteRecoveryStore.readPayloadObject(
                descriptor: source.descriptor, maximum: 1_048_576)
        }
        var rewalk = try openCurrentRoot()
        defer { rewalk.close() }
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(rootIdentity,
            try ProjectFileWriteRecoveryStore.identity(rewalk.descriptor)) else { return false }
        for (index, component) in contract.path.components.dropLast().enumerated() {
            let next = try RecoveryDescriptor.openDirectory(parent: rewalk.descriptor, name: component.bytes, budget: budget)
            guard ProjectFileWriteRecoveryIdentityContinuity.directory(ancestry[index],
                    try ProjectFileWriteRecoveryStore.identity(next.descriptor)) else {
                next.close(); return false
            }
            rewalk.close(); rewalk = next
        }
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(expectedParent,
                try ProjectFileWriteRecoveryStore.identity(rewalk.descriptor)),
              try ProjectFileWriteRecoveryStore.identity(parent: rewalk.descriptor,
                name: contract.path.components.last!.bytes) == object.identity else { return false }
        guard try ProjectFileWriteStageWorker().verifyExisting(
            descriptor: source.descriptor, bytes: object.bytes, contract: contract) == expectedIdentity else {
            return false
        }
        return try ProjectFileWriteRecoveryStore.identity(
            parent: parent.descriptor, name: contract.path.components.last!.bytes) == object.identity
            && ProjectFileWriteRecoveryStore.matches(
                object, identity: expectedIdentity, payload: payload)
    }

    func close() { close(acceptingSealedContinuation: false) }

    fileprivate func closeSealedStageContinuation() {
        close(acceptingSealedContinuation: true)
    }

    private func close(acceptingSealedContinuation: Bool) {
        let reentrant = isCurrentThreadInLifecycle
        condition.lock()
        if cleanupComplete { condition.unlock(); return }
        if stageContinuationSealed, !acceptingSealedContinuation {
            condition.unlock()
            return
        }
        if acceptingSealedContinuation { stageContinuationSealed = false }
        closeRequested = true
        let shouldClean: Bool
        if activeUses == 0, !cleanupClaimed {
            cleanupClaimed = true
            shouldClean = true
        } else {
            shouldClean = false
        }
        if !shouldClean {
            if reentrant { condition.unlock(); return }
            while !cleanupComplete { condition.wait() }
            condition.unlock()
            return
        }
        condition.unlock()
        performCleanup()
    }

    fileprivate func lockStageContinuationSeal() { condition.lock() }

    fileprivate func unlockStageContinuationSeal() { condition.unlock() }

    fileprivate func canSealStageContinuationLocked() -> Bool {
        !closeRequested && !stageContinuationSealed
            && stagePreparationStarted && activeUses > 0
            && isCurrentThreadInLifecycle
    }

    fileprivate func sealStageContinuationLocked() {
        stageContinuationSealed = true
    }

    deinit { close() }

    private enum UseKind { case ordinary, createNamespace, prepareStage, classify }

    private func beginUse(_ kind: UseKind) throws {
        condition.lock()
        guard !closeRequested else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        switch kind {
        case .ordinary:
            guard !namespaceCreated else {
                condition.unlock()
                throw ProjectFileWriteRecoveryStoreError.invalidState
            }
        case .createNamespace:
            guard !namespaceCreated else {
                condition.unlock()
                throw ProjectFileWriteRecoveryStoreError.invalidState
            }
            namespaceCreated = true
        case .prepareStage:
            guard namespaceCreated, !stagePreparationStarted,
                  case .arming = binding else {
                condition.unlock()
                throw ProjectFileWriteRecoveryStoreError.invalidState
            }
            stagePreparationStarted = true
        case .classify:
            guard case .recovery = binding, !classificationConsumed else {
                condition.unlock()
                throw ProjectFileWriteRecoveryStoreError.staleCandidate
            }
            classificationConsumed = true
        }
        activeUses += 1
        condition.unlock()
        markCurrentThreadLifecycle(entering: true)
    }

    private func finishUse() {
        markCurrentThreadLifecycle(entering: false)
        condition.lock()
        activeUses -= 1
        let shouldClean = closeRequested && activeUses == 0 && !cleanupClaimed
        if shouldClean { cleanupClaimed = true }
        condition.broadcast()
        condition.unlock()
        if shouldClean { performCleanup() }
    }

    private func performCleanup() {
        markCurrentThreadLifecycle(entering: true)
        root.close()
        if let scoping, let selectedURL { scoping.stop(selectedURL) }
        markCurrentThreadLifecycle(entering: false)
        condition.lock()
        cleanupComplete = true
        condition.broadcast()
        condition.unlock()
    }

    private var isCurrentThreadInLifecycle: Bool {
        (Thread.current.threadDictionary[lifecycleThreadKey] as? Int ?? 0) > 0
    }

    private func markCurrentThreadLifecycle(entering: Bool) {
        let values = Thread.current.threadDictionary
        let count = values[lifecycleThreadKey] as? Int ?? 0
        if entering { values[lifecycleThreadKey] = count + 1 }
        else if count > 1 { values[lifecycleThreadKey] = count - 1 }
        else { values.removeObject(forKey: lifecycleThreadKey) }
    }
}

final class ProjectFileWriteRecoveryStore: @unchecked Sendable {
    private static let recoveryLeaf = Data("source-save-recovery".utf8)
    fileprivate static let lockLeaf = Data(".recovery.lock".utf8)
    fileprivate static let activeLeaf = Data("active".utf8)
    private static let activeKnownLeaves: Set<Data> = [
        Data(ProjectFileWriteRecoveryRecordCodec.baselineLeaf.utf8),
        Data(ProjectFileWriteRecoveryRecordCodec.proposalLeaf.utf8),
        Data(ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf.utf8),
        Data(ProjectFileWriteRecoveryRecordCodec.anchorLeaf.utf8),
        Data(ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf.utf8),
        Data(ProjectFileWriteRecoveryRecordCodec.verifiedLeaf.utf8),
    ]

    private let finalizationCheckpoint: @Sendable (ProjectFileWriteFinalizationBoundary) throws -> Void
    private let inspectionCheckpoint: @Sendable (ProjectFileWriteRecoveryInspectionBoundary) throws -> Void
    private let appRoot: URL
    private let budget: ProjectResourceBudget
    private let stageWorker: ProjectFileWriteStageWorker
    private let exchanger: any ProjectFileWriteDescriptorExchanging
    private let transactionIDGenerator: any ProjectFileWriteTransactionIDGenerating
    private let stageCheckpoint:
        @Sendable (ProjectFileWriteRecoveryStageBoundary) throws -> Void
    private let checkpoint: @Sendable (ProjectFileWriteRecoveryStoreBoundary) throws -> Void
    private let storeID = UUID()

    init(
        appRoot: URL,
        budget: ProjectResourceBudget,
        stageByteWriter: any ProjectFileWriteStageByteWriting =
            ProjectFileWritePOSIXStageByteWriter(),
        exchanger: any ProjectFileWriteDescriptorExchanging =
            ProjectFileWritePOSIXDescriptorExchanger(),
        transactionIDGenerator: any ProjectFileWriteTransactionIDGenerating =
            ProjectFileWriteRandomTransactionIDGenerator(),
        finalizationCheckpoint: @escaping @Sendable (ProjectFileWriteFinalizationBoundary) throws -> Void = { _ in },
        inspectionCheckpoint: @escaping @Sendable (ProjectFileWriteRecoveryInspectionBoundary) throws -> Void = { _ in },
        stageCheckpoint: @escaping @Sendable
            (ProjectFileWriteRecoveryStageBoundary) throws -> Void = { _ in },
        checkpoint: @escaping @Sendable (ProjectFileWriteRecoveryStoreBoundary) throws -> Void
            = { _ in }
    ) {
        self.appRoot = appRoot
        self.budget = budget
        self.stageWorker = ProjectFileWriteStageWorker(byteWriter: stageByteWriter)
        self.exchanger = exchanger
        self.transactionIDGenerator = transactionIDGenerator
        self.finalizationCheckpoint = finalizationCheckpoint
        self.inspectionCheckpoint = inspectionCheckpoint
        self.stageCheckpoint = stageCheckpoint
        self.checkpoint = checkpoint
    }

    fileprivate struct ProfileFinalizationState {
        let hasActive: Bool
        let current: ProjectFileWriteRecoveryObject?
        let canAdmit: Bool
    }

    private static let knownProfileLeaves: Set<Data> = [
        lockLeaf, activeLeaf, Data(ProjectFileWriteFinalizationCodec.currentLeaf.utf8),
        Data(ProjectFileWriteFinalizationCodec.nextLeaf.utf8),
    ]

    /// Resolves only a complete, mutually authenticated publication pair. The
    /// permanent record is never deleted or promoted by recovery.
    private static func retirePublicationTemporary(
        profile: Int32, profileID: UUID,
        profileIdentity: ProjectFileWriteRecoveryIdentityV1,
        recoveryIdentity: ProjectFileWriteRecoveryIdentityV1,
        lockIdentity: ProjectFileWriteRecoveryIdentityV1,
        children: Set<Data>, budget: ProjectResourceBudget,
        hierarchyIsCurrent: () throws -> Bool,
        checkpoint: (ProjectFileWriteFinalizationBoundary) throws -> Void
    ) throws {
        let currentName = Data(ProjectFileWriteFinalizationCodec.currentLeaf.utf8)
        let nextName = Data(ProjectFileWriteFinalizationCodec.nextLeaf.utf8)
        guard children.contains(currentName), children.contains(nextName) else {
            throw ProjectFileWriteRecoveryStoreError.retained
        }
        let current = try readObject(parent: profile, name: currentName,
            maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount, budget: budget)
        let next = try readObject(parent: profile, name: nextName,
            maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount, budget: budget)
        let currentValue = try ProjectFileWriteFinalizationCodec.decode(current.bytes)
        let nextValue = try ProjectFileWriteFinalizationCodec.decode(next.bytes)
        let currentProof = try ProjectFileWriteRecoveryRecordCodec.inspectVerified(currentValue.verified.bytes)
        let nextProof = try ProjectFileWriteRecoveryRecordCodec.inspectVerified(nextValue.verified.bytes)
        for (object, value, proof) in [(current, currentValue, currentProof), (next, nextValue, nextProof)] {
            guard object.identity.group == profileIdentity.group,
                  ProjectFileWriteRecoveryIdentityContinuity.directory(value.profileIdentity, profileIdentity),
                  proof.transaction.profileID == profileID.uuidString.lowercased(),
                  proof.slot.lockIdentity == lockIdentity,
                  ProjectFileWriteRecoveryIdentityContinuity.directory(proof.slot.recoveryRootIdentity, recoveryIdentity) else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
        }
        func isSuccessor(_ successor: ProjectFileWriteFinalizationRecord,
                         _ predecessor: ProjectFileWriteFinalizationRecord,
                         _ predecessorObject: ProjectFileWriteRecoveryObject) -> Bool {
            guard predecessor.generation < UInt64.max,
                  successor.generation == predecessor.generation + 1,
                  successor.publicationID != predecessor.publicationID,
                  successor.predecessor == ProjectFileWriteRecoveryRecordLinkV1(
                    identity: predecessorObject.identity,
                    leaf: ProjectFileWriteFinalizationCodec.currentLeaf,
                    sha256: sha256(predecessorObject.bytes)) else { return false }
            switch (predecessor.state, successor.state) {
            case (.pending, .completed):
                return successor.verified == predecessor.verified
            case (.completed, .pending):
                // Both proofs were inspected and bound to the same profile and
                // lock above. A pending supersession belongs to a new attempt.
                return predecessor.generation <= UInt64.max - 2
                    && currentProof.transaction != nextProof.transaction
            default: return false
            }
        }
        guard isSuccessor(currentValue, nextValue, next)
                || isSuccessor(nextValue, currentValue, current) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let completing = currentValue.verified == nextValue.verified
        let pendingProof = currentValue.state == .pending ? currentProof : nextProof
        func authenticatePair() throws {
            let namedActive = try optionalIdentity(parent: profile, name: activeLeaf)
            let activeMatches = completing ? namedActive == nil : namedActive.map({
                privateDirectoryIdentityIsValid($0)
                    && ProjectFileWriteRecoveryIdentityContinuity.directory(pendingProof.slot.activeIdentity, $0)
            }) == true
            guard activeMatches else { throw ProjectFileWriteRecoveryStoreError.changed }
            if !completing {
                let active = try RecoveryDescriptor.openDirectory(parent: profile, name: activeLeaf, budget: budget)
                defer { active.close() }
                let expected = currentValue.state == .pending ? currentValue.verified : nextValue.verified
                let surviving = try readObject(parent: active.descriptor,
                    name: Data(ProjectFileWriteRecoveryRecordCodec.verifiedLeaf.utf8),
                    maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount, budget: budget)
                guard try identity(active.descriptor) == namedActive,
                      try identity(parent: profile, name: activeLeaf) == namedActive,
                      surviving.identity == expected.identity, surviving.bytes == expected.bytes else {
                    throw ProjectFileWriteRecoveryStoreError.changed
                }
            }
            guard try hierarchyIsCurrent(),
                  try names(profile, maximum: 5, budget: budget) == children,
                  try readObject(parent: profile, name: currentName,
                    maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount, budget: budget) == current,
                  try readObject(parent: profile, name: nextName,
                    maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount, budget: budget) == next else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
        }
        // A durable current is required before retiring its only redundant
        // publication partner, including when a crash preceded the first sync.
        try checkpoint(.stabilizePublicationPair)
        try authenticatePair()
        let file = try RecoveryDescriptor.openRegularFile(parent: profile, name: currentName, budget: budget)
        guard try identity(file.descriptor) == current.identity else {
            file.close(); throw ProjectFileWriteRecoveryStoreError.changed
        }
        defer { file.close() }
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(file.descriptor) }) == 0 else { throw failure() }
        file.close()
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(profile) }) == 0 else { throw failure() }
        try checkpoint(.retirePublicationTemporary)
        try authenticatePair()
        guard try withName(nextName, { name in
            try ProjectFileWriteMutationScope.perform { Darwin.unlinkat(profile, name, 0) }
        }) == 0 else { throw failure() }
        try checkpoint(.syncProfileAfterPublicationRetirement)
        guard try hierarchyIsCurrent(),
              try names(profile, maximum: 5, budget: budget) == children.subtracting([nextName]),
              try readObject(parent: profile, name: currentName,
                maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount, budget: budget) == current else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(profile) }) == 0 else { throw failure() }
        try checkpoint(.publicationRetirementReadback)
        guard try hierarchyIsCurrent(),
              try names(profile, maximum: 5, budget: budget) == children.subtracting([nextName]),
              try readObject(parent: profile, name: currentName,
                maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount, budget: budget) == current else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
    }

    /// Both startup and admission use this exact locked, bounded state table.
    /// Completed evidence describes history only; active always blocks a save.
    fileprivate static func inspectProfileFinalization(
        appRoot: URL, appIdentity: ProjectFileWriteRecoveryIdentityV1,
        profile: Int32, profileID: UUID,
        profileIdentity: ProjectFileWriteRecoveryIdentityV1,
        recoveryIdentity: ProjectFileWriteRecoveryIdentityV1,
        lockIdentity: ProjectFileWriteRecoveryIdentityV1,
        budget: ProjectResourceBudget,
        checkpoint: (ProjectFileWriteFinalizationBoundary) throws -> Void
    ) throws -> ProfileFinalizationState {
        func hierarchyIsCurrent() throws -> Bool {
            try recoveryHierarchyIsCurrent(appRoot: appRoot, appIdentity: appIdentity,
                recoveryIdentity: recoveryIdentity, profileIdentity: profileIdentity,
                lockIdentity: lockIdentity, profileLeaf: Self.profileLeaf(profileID), budget: budget)
        }
        var children = try names(profile, maximum: 5, budget: budget)
        guard children.isSubset(of: knownProfileLeaves), children.contains(lockLeaf),
              try identity(parent: profile, name: lockLeaf) == lockIdentity,
              ProjectFileWriteRecoveryIdentityContinuity.directory(profileIdentity, try identity(profile)) else {
            throw ProjectFileWriteRecoveryStoreError.retained
        }
        let currentName = Data(ProjectFileWriteFinalizationCodec.currentLeaf.utf8)
        let nextName = Data(ProjectFileWriteFinalizationCodec.nextLeaf.utf8)
        if children.contains(nextName) {
            try retirePublicationTemporary(profile: profile, profileID: profileID,
                profileIdentity: profileIdentity, recoveryIdentity: recoveryIdentity,
                lockIdentity: lockIdentity, children: children, budget: budget,
                hierarchyIsCurrent: hierarchyIsCurrent, checkpoint: checkpoint)
            children.remove(nextName)
        }
        let hasActive = children.contains(activeLeaf)
        guard children.contains(currentName) else {
            return .init(hasActive: hasActive, current: nil, canAdmit: !hasActive)
        }
        let current = try readObject(parent: profile, name: currentName,
            maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount, budget: budget)
        let value = try ProjectFileWriteFinalizationCodec.decode(current.bytes)
        let proof = try ProjectFileWriteRecoveryRecordCodec.inspectVerified(value.verified.bytes)
        guard current.identity.group == profileIdentity.group,
              ProjectFileWriteRecoveryIdentityContinuity.directory(value.profileIdentity, profileIdentity),
              proof.transaction.profileID == profileID.uuidString.lowercased(),
              proof.slot.lockIdentity == lockIdentity,
              ProjectFileWriteRecoveryIdentityContinuity.directory(proof.slot.recoveryRootIdentity, recoveryIdentity) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        if hasActive, value.state == .pending {
            let active = try RecoveryDescriptor.openDirectory(parent: profile, name: activeLeaf, budget: budget)
            defer { active.close() }
            guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                proof.slot.activeIdentity, try identity(active.descriptor)),
                  try identity(parent: profile, name: activeLeaf) == identity(active.descriptor) else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            let verifiedName = Data(ProjectFileWriteRecoveryRecordCodec.verifiedLeaf.utf8)
            if try optionalIdentity(parent: active.descriptor, name: verifiedName) != nil {
                let surviving = try readObject(parent: active.descriptor, name: verifiedName,
                    maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount, budget: budget)
                guard surviving.identity == value.verified.identity,
                      surviving.bytes == value.verified.bytes else {
                    throw ProjectFileWriteRecoveryStoreError.changed
                }
            }
        }
        guard !hasActive, value.state == .completed else {
            return .init(hasActive: hasActive, current: current, canAdmit: false)
        }
        guard value.generation <= UInt64.max - 2 else {
            return .init(hasActive: false, current: current, canAdmit: false)
        }
        let file = try RecoveryDescriptor.openRegularFile(parent: profile, name: currentName, budget: budget)
        defer { file.close() }
        guard try identity(file.descriptor) == current.identity,
              try identity(parent: profile, name: currentName) == current.identity,
              try readExact(file.descriptor, maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount) == current.bytes else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        try checkpoint(.stabilizeRecord)
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(file.descriptor) }) == 0 else { throw failure() }
        try checkpoint(.stabilizeProfile)
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(profile) }) == 0 else { throw failure() }
        try checkpoint(.stabilizationReadback)
        guard try identity(file.descriptor) == current.identity,
              try readExact(file.descriptor, maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount) == current.bytes,
              try identity(parent: profile, name: currentName) == current.identity,
              try identity(parent: profile, name: lockLeaf) == lockIdentity,
              ProjectFileWriteRecoveryIdentityContinuity.directory(profileIdentity, try identity(profile)),
              try names(profile, maximum: 5, budget: budget) == children else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        return .init(hasActive: false, current: current, canAdmit: true)
    }

    func nextTransactionID() -> UUID {
        transactionIDGenerator.nextTransactionID()
    }

    func classifyStartup(profileID: UUID)
        throws -> ProjectFileWriteRecoveryStartupClassification {
        let app = try RecoveryDescriptor.open(url: appRoot, budget: budget)
        defer { app.close() }
        let appIdentity = try Self.identity(app.descriptor)
        guard Self.privateDirectoryIdentityIsValid(appIdentity) else {
            return .corruptRetained
        }
        let recovery: RecoveryDescriptor
        do {
            guard let opened = try RecoveryDescriptor.openOptionalDirectory(
                parent: app.descriptor, name: Self.recoveryLeaf, budget: budget)
            else { return .available }
            recovery = opened
        } catch ProjectFileWriteRecoveryStoreError.wrongType {
            return .corruptRetained
        }
        defer { recovery.close() }
        guard try Self.isPrivateDirectory(recovery.descriptor) else {
            return .corruptRetained
        }
        let key = RecoveryProcessGate.Key(
            appDevice: appIdentity.device, appInode: appIdentity.inode,
            profileID: profileID)
        guard let gate = RecoveryProcessGate.acquire(key) else { return .busy }
        defer { gate.release() }
        let profileLeaf = try Self.profileLeaf(profileID)
        let profile: RecoveryDescriptor
        do {
            guard let opened = try RecoveryDescriptor.openOptionalDirectory(
                parent: recovery.descriptor, name: profileLeaf, budget: budget)
            else { return .available }
            profile = opened
        } catch ProjectFileWriteRecoveryStoreError.wrongType {
            return .corruptRetained
        }
        defer { profile.close() }
        guard try Self.isPrivateDirectory(profile.descriptor) else {
            return .corruptRetained
        }
        try checkpoint(.classifyProfileBeforeLock)
        let lock: RecoveryDescriptor
        do {
            guard let existing = try RecoveryDescriptor.openOptionalLock(
                parent: profile.descriptor, name: Self.lockLeaf, budget: budget)
            else { return .partialRetained }
            lock = existing
        } catch {
            return .corruptRetained
        }
        defer { lock.close() }
        guard try Self.isPrivateLock(lock.descriptor) else {
            return .corruptRetained
        }
        guard try Self.acquireLock(lock.descriptor) else { return .busy }
        defer { _ = flock(lock.descriptor, LOCK_UN) }

        do {
            guard try Self.recoveryHierarchyIsCurrent(
                appRoot: appRoot, appIdentity: appIdentity,
                recoveryIdentity: Self.identity(recovery.descriptor),
                profileIdentity: Self.identity(profile.descriptor),
                lockIdentity: Self.identity(lock.descriptor),
                profileLeaf: profileLeaf, budget: budget) else {
                return .corruptRetained
            }
        } catch ProjectFileWriteRecoveryStoreError.wrongType {
            return .corruptRetained
        }
        let state: ProfileFinalizationState
        do {
            try checkpoint(.classifyLockedState)
            state = try Self.inspectProfileFinalization(
                appRoot: appRoot, appIdentity: appIdentity, profile: profile.descriptor, profileID: profileID,
                profileIdentity: Self.identity(profile.descriptor),
                recoveryIdentity: Self.identity(recovery.descriptor),
                lockIdentity: Self.identity(lock.descriptor), budget: budget,
                checkpoint: finalizationCheckpoint)
            guard try Self.recoveryHierarchyIsCurrent(
                appRoot: appRoot, appIdentity: appIdentity,
                recoveryIdentity: Self.identity(recovery.descriptor),
                profileIdentity: Self.identity(profile.descriptor),
                lockIdentity: Self.identity(lock.descriptor),
                profileLeaf: profileLeaf, budget: budget) else { return .corruptRetained }
        } catch { return .unknownRetained }
        guard state.hasActive else { return state.canAdmit ? .available : .partialRetained }
        return try classifyActive(
            parent: profile.descriptor, profileID: profileID,
            recoveryIdentity: try Self.identity(recovery.descriptor),
            lockIdentity: try Self.identity(lock.descriptor))
    }

    func beginSession(profileID: UUID) throws -> ProjectFileWriteRecoverySession {
        let app = try RecoveryDescriptor.open(url: appRoot, budget: budget)
        let appIdentity = try Self.identity(app.descriptor)
        guard Self.privateDirectoryIdentityIsValid(appIdentity) else {
            app.close(); throw ProjectFileWriteRecoveryStoreError.changed
        }
        let key = RecoveryProcessGate.Key(
            appDevice: appIdentity.device, appInode: appIdentity.inode,
            profileID: profileID)
        guard let gate = RecoveryProcessGate.acquire(key) else {
            app.close(); throw ProjectFileWriteRecoveryStoreError.busy
        }
        do {
            let recovery = try Self.openOrCreatePrivateDirectory(
                parent: app.descriptor, name: Self.recoveryLeaf, budget: budget,
                checkpoint: checkpoint,
                create: .createRecoveryRoot, syncChild: .syncRecoveryRoot,
                syncParent: .syncAppAfterRecoveryRoot)
            let profile = try Self.openOrCreatePrivateDirectory(
                parent: recovery.descriptor, name: try Self.profileLeaf(profileID),
                budget: budget, checkpoint: checkpoint,
                create: .createProfile, syncChild: .syncProfile,
                syncParent: .syncRecoveryAfterProfile)
            let names = try Self.names(profile.descriptor, maximum: 5, budget: budget)
            guard names.isSubset(of: Self.knownProfileLeaves) else {
                throw ProjectFileWriteRecoveryStoreError.retained
            }
            let lock = try Self.openOrCreatePrivateLock(
                parent: profile.descriptor, name: Self.lockLeaf, budget: budget,
                checkpoint: checkpoint)
            guard try Self.acquireLock(lock.descriptor) else {
                lock.close(); throw ProjectFileWriteRecoveryStoreError.busy
            }
            do {
                let state = try Self.inspectProfileFinalization(
                    appRoot: appRoot, appIdentity: appIdentity, profile: profile.descriptor, profileID: profileID,
                    profileIdentity: Self.identity(profile.descriptor),
                    recoveryIdentity: Self.identity(recovery.descriptor),
                    lockIdentity: Self.identity(lock.descriptor), budget: budget,
                    checkpoint: finalizationCheckpoint)
                guard state.canAdmit, try Self.recoveryHierarchyIsCurrent(
                    appRoot: appRoot, appIdentity: appIdentity,
                    recoveryIdentity: Self.identity(recovery.descriptor),
                    profileIdentity: Self.identity(profile.descriptor),
                    lockIdentity: Self.identity(lock.descriptor),
                    profileLeaf: Self.profileLeaf(profileID), budget: budget) else {
                    throw ProjectFileWriteRecoveryStoreError.retained
                }
                return ProjectFileWriteRecoverySession(
                    profileID: profileID, appRoot: appRoot,
                    appIdentity: appIdentity, profileIdentity: try Self.identity(profile.descriptor),
                    app: app, recovery: recovery,
                    profile: profile, lock: lock, processGate: gate,
                    budget: budget, storeID: storeID, stageWorker: stageWorker,
                    exchanger: exchanger,
                    currentFinalization: state.current,
                    recoveryIdentity: try Self.identity(recovery.descriptor),
                    lockIdentity: try Self.identity(lock.descriptor),
                    finalizationCheckpoint: finalizationCheckpoint,
                    stageCheckpoint: stageCheckpoint,
                    checkpoint: checkpoint)
            } catch {
                _ = flock(lock.descriptor, LOCK_UN)
                lock.close()
                throw error
            }
        } catch {
            gate.release(); app.close()
            throw error
        }
    }

    func projectSelectionRequest(
        for candidate: ProjectFileWriteRecoveryCandidate,
        scoping: any ProjectFileWriteRecoverySecurityScoping
            = ProjectFileWriteRecoveryURLSecurityScoping()
    ) throws -> ProjectFileWriteRecoveryProjectSelectionRequest {
        guard candidate.storeID == storeID, candidate.owner.claim() else {
            throw ProjectFileWriteRecoveryStoreError.staleCandidate
        }
        return ProjectFileWriteRecoveryProjectSelectionRequest(
            binding: .recovery(
                storeID: storeID, profileID: candidate.profileID,
                fingerprint: candidate.fingerprint),
            expectedRootIdentity: candidate.expectedRootIdentity,
            scoping: scoping, budget: budget)
    }

    func classifyProject(
        candidate: ProjectFileWriteRecoveryCandidate,
        using projectGrant: ProjectFileWriteRecoveryProjectGrant
    ) throws -> ProjectFileWriteRecoveryProjectClassification {
        guard candidate.storeID == storeID,
              projectGrant.matches(.recovery(
                storeID: storeID, profileID: candidate.profileID,
                fingerprint: candidate.fingerprint)) else {
            throw ProjectFileWriteRecoveryStoreError.staleCandidate
        }
        let app = try RecoveryDescriptor.open(url: appRoot, budget: budget)
        defer { app.close() }
        let appIdentity = try Self.identity(app.descriptor)
        guard Self.privateDirectoryIdentityIsValid(appIdentity) else {
            throw ProjectFileWriteRecoveryStoreError.staleCandidate
        }
        let key = RecoveryProcessGate.Key(
            appDevice: appIdentity.device, appInode: appIdentity.inode,
            profileID: candidate.profileID)
        guard let gate = RecoveryProcessGate.acquire(key) else {
            throw ProjectFileWriteRecoveryStoreError.busy
        }
        defer { gate.release() }
        guard let recovery = try RecoveryDescriptor.openOptionalDirectory(
            parent: app.descriptor, name: Self.recoveryLeaf, budget: budget) else {
            throw ProjectFileWriteRecoveryStoreError.staleCandidate
        }
        defer { recovery.close() }
        guard try Self.isPrivateDirectory(recovery.descriptor),
              let profile = try RecoveryDescriptor.openOptionalDirectory(
                parent: recovery.descriptor,
                name: try Self.profileLeaf(candidate.profileID), budget: budget),
              try Self.isPrivateDirectory(profile.descriptor) else {
            throw ProjectFileWriteRecoveryStoreError.staleCandidate
        }
        defer { profile.close() }
        let lockDescriptor = try RecoveryDescriptor.openLock(
            parent: profile.descriptor, name: Self.lockLeaf, budget: budget)
        defer { lockDescriptor.close() }
        guard try Self.isPrivateLock(lockDescriptor.descriptor),
              try Self.acquireLock(lockDescriptor.descriptor) else {
            throw ProjectFileWriteRecoveryStoreError.busy
        }
        defer { _ = flock(lockDescriptor.descriptor, LOCK_UN) }
        let active = try RecoveryDescriptor.openDirectory(
            parent: profile.descriptor, name: Self.activeLeaf, budget: budget)
        defer { active.close() }
        guard try Self.isPrivateDirectory(active.descriptor) else {
            throw ProjectFileWriteRecoveryStoreError.staleCandidate
        }
        let names = try Self.names(active.descriptor, maximum: 7, budget: budget)
        guard names.isSubset(of: Self.activeKnownLeaves) else {
            throw ProjectFileWriteRecoveryStoreError.retained
        }
        let graph = try Self.readActiveGraph(
            active: active.descriptor, names: names,
            profileID: candidate.profileID,
            recoveryIdentity: try Self.identity(recovery.descriptor),
            lockIdentity: try Self.identity(lockDescriptor.descriptor),
            budget: budget)
        guard graph.fingerprint == candidate.fingerprint,
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                candidate.expectedRootIdentity,
                graph.expectedRootIdentity) else {
            throw ProjectFileWriteRecoveryStoreError.staleCandidate
        }
        return try projectGrant.classify(graph: graph, inspectionCheckpoint: inspectionCheckpoint)
    }

    private func classifyActive(
        parent: Int32,
        profileID: UUID,
        recoveryIdentity: ProjectFileWriteRecoveryIdentityV1,
        lockIdentity: ProjectFileWriteRecoveryIdentityV1
    ) throws -> ProjectFileWriteRecoveryStartupClassification {
        let active: RecoveryDescriptor
        do {
            active = try RecoveryDescriptor.openDirectory(
                parent: parent, name: Self.activeLeaf, budget: budget)
        } catch {
            return .corruptRetained
        }
        defer { active.close() }
        guard try Self.isPrivateDirectory(active.descriptor) else {
            return .corruptRetained
        }
        let names: Set<Data>
        do { names = try Self.names(active.descriptor, maximum: 7, budget: budget) }
        catch ProjectFileWriteRecoveryStoreError.retained { return .unknownRetained }
        guard names.isSubset(of: Self.activeKnownLeaves) else {
            return .unknownRetained
        }
        let required: Set<Data> = [
            Data(ProjectFileWriteRecoveryRecordCodec.baselineLeaf.utf8),
            Data(ProjectFileWriteRecoveryRecordCodec.proposalLeaf.utf8),
            Data(ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf.utf8),
            Data(ProjectFileWriteRecoveryRecordCodec.anchorLeaf.utf8),
        ]
        let verifiedLeaf = Data(ProjectFileWriteRecoveryRecordCodec.verifiedLeaf.utf8)
        guard names.contains(verifiedLeaf) || required.isSubset(of: names) else {
            return .partialRetained
        }
        do {
            let graph = try Self.readActiveGraph(
                active: active.descriptor, names: names, profileID: profileID,
                recoveryIdentity: recoveryIdentity, lockIdentity: lockIdentity,
                budget: budget)
            return .projectReauthorizationRequired(ProjectFileWriteRecoveryCandidate(
                fingerprint: graph.fingerprint, profileID: profileID,
                expectedRootIdentity: graph.expectedRootIdentity,
                storeID: storeID, owner: RecoveryCandidateOwner()))
        } catch ProjectFileWriteRecoveryRecordError.unsupportedSchema {
            return .unsupportedRetained
        } catch ProjectFileWriteRecoveryRecordError.oversized {
            return .unsupportedRetained
        } catch ProjectFileWriteRecoveryStoreError.unsupported {
            return .unsupportedRetained
        } catch {
            return .corruptRetained
        }
    }

    private static func readActiveGraph(
        active: Int32,
        names: Set<Data>,
        profileID: UUID,
        recoveryIdentity: ProjectFileWriteRecoveryIdentityV1,
        lockIdentity: ProjectFileWriteRecoveryIdentityV1,
        budget: ProjectResourceBudget
    ) throws -> RecoveryAppGraph {
        let baselineName = Data(ProjectFileWriteRecoveryRecordCodec.baselineLeaf.utf8)
        let proposalName = Data(ProjectFileWriteRecoveryRecordCodec.proposalLeaf.utf8)
        let contractName = Data(ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf.utf8)
        let anchorName = Data(ProjectFileWriteRecoveryRecordCodec.anchorLeaf.utf8)
        let stageName = Data(ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf.utf8)
        let verifiedName = Data(ProjectFileWriteRecoveryRecordCodec.verifiedLeaf.utf8)
        func optionalObject(_ name: Data, maximum: Int) throws
            -> ProjectFileWriteRecoveryObject? {
            guard names.contains(name) else { return nil }
            return try readObject(
                parent: active, name: name, maximum: maximum, budget: budget)
        }
        let baseline = try optionalObject(baselineName, maximum: 1_048_576)
        let proposal = try optionalObject(proposalName, maximum: 1_048_576)
        let sourceContract = try optionalObject(
            contractName,
            maximum: ProjectFileWriteSourceContractCodec.maximumEncodedByteCount)
        let anchor = try optionalObject(
            anchorName, maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount)
        let stageReady = try optionalObject(
            stageName, maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount)
        let verified = try optionalObject(
            verifiedName, maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount)
        let activeIdentity = try identity(active)
        let orderedObjects: [(Data, ProjectFileWriteRecoveryObject)] = [
            (baselineName, baseline), (proposalName, proposal),
            (contractName, sourceContract), (anchorName, anchor),
            (stageName, stageReady), (verifiedName, verified),
        ].compactMap { name, object in object.map { (name, $0) } }

        if let verified {
            let inspection = try ProjectFileWriteRecoveryRecordCodec
                .inspectVerified(verified.bytes)
            let all: Set<Data> = [baselineName, proposalName, contractName,
                                  anchorName, stageName, verifiedName]
            let legalPrefixes: [(Int, Set<Data>)] = [
                (0, all),
                (4, all.subtracting([baselineName])),
                (5, all.subtracting([baselineName, proposalName])),
                (6, all.subtracting([baselineName, proposalName, contractName])),
                (7, all.subtracting([baselineName, proposalName, contractName,
                                     anchorName])),
                (8, [verifiedName]),
            ]
            guard let appPrefix = legalPrefixes.first(where: { $0.1 == names })?.0,
                  inspection.transaction.profileID == profileID.uuidString.lowercased(),
                  ProjectFileWriteRecoveryIdentityContinuity.directory(
                    inspection.slot.recoveryRootIdentity, recoveryIdentity),
                  ProjectFileWriteRecoveryIdentityContinuity.regular(
                    inspection.slot.lockIdentity, lockIdentity),
                  ProjectFileWriteRecoveryIdentityContinuity.directory(
                    inspection.slot.activeIdentity, activeIdentity),
                  inspection.stageIdentity == inspection.displaced.identity,
                  inspection.stagePayload == inspection.displaced.payload,
                  inspection.stageSourceContract == inspection.displaced.sourceContract else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            if let baseline, !matches(
                baseline, identity: inspection.copies.baseline.identity,
                payload: inspection.copies.baseline.payload) {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            if let proposal, !matches(
                proposal, identity: inspection.copies.proposal.identity,
                payload: inspection.copies.proposal.payload) {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            if let sourceContract, !matches(
                sourceContract, identity: inspection.copies.sourceContract.identity,
                payload: inspection.copies.sourceContract.payload) {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            if let anchor, !matches(anchor, link: inspection.anchorLink) {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            if let stageReady, !matches(stageReady, link: inspection.stageReadyLink) {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            let anchorValue = try anchor.map {
                try ProjectFileWriteRecoveryRecordCodec.decodeAnchor($0.bytes)
            }
            let stageInspection = try stageReady.map {
                try ProjectFileWriteRecoveryRecordCodec.inspectStageReady($0.bytes)
            }
            if let anchorValue {
                guard anchorValue.transaction == inspection.transaction,
                      anchorValue.copies == inspection.copies,
                      ProjectFileWriteRecoveryIdentityContinuity.directory(
                        anchorValue.project.rootIdentity,
                        inspection.project.rootIdentity),
                      ProjectFileWriteRecoveryIdentityContinuity.directory(
                        anchorValue.source.parentIdentity,
                        inspection.sourceParentIdentity),
                      anchorValue.source.originalIdentity == inspection.displaced.identity
                else { throw ProjectFileWriteRecoveryStoreError.changed }
            }
            if let stageInspection {
                guard stageInspection.transaction == inspection.transaction,
                      stageInspection.anchorLink == inspection.anchorLink,
                      stageInspection.namespaceReadyLink == inspection.namespaceReadyLink,
                      stageInspection.stageIdentity == inspection.committed.identity,
                      stageInspection.stagePayload == inspection.committed.payload,
                      stageInspection.sourceContract == inspection.committed.sourceContract,
                      slotsMatch(stageInspection.slot, inspection.slot),
                      projectsMatch(stageInspection.project, inspection.project)
                else { throw ProjectFileWriteRecoveryStoreError.changed }
            }
            return RecoveryAppGraph(
                baseline: baseline, proposal: proposal,
                sourceContract: sourceContract, anchorObject: anchor,
                stageReadyObject: stageReady, verifiedObject: verified,
                anchor: anchorValue, stageReady: stageInspection,
                verified: inspection, appCleanupPrefix: appPrefix,
                fingerprint: fingerprint(orderedObjects))
        }

        guard let baseline, let proposal, let sourceContract, let anchor else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let anchorValue = try ProjectFileWriteRecoveryRecordCodec.decodeAnchor(anchor.bytes)
        guard anchorValue.transaction.profileID == profileID.uuidString.lowercased(),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                anchorValue.slot.recoveryRootIdentity, recoveryIdentity),
              ProjectFileWriteRecoveryIdentityContinuity.regular(
                anchorValue.slot.lockIdentity, lockIdentity),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                anchorValue.slot.activeIdentity, activeIdentity) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        _ = try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            ProjectFileWriteRecoveryGraphObjects(
                baseline: baseline, proposal: proposal, sourceContract: sourceContract,
                anchor: anchor, namespaceReady: nil, stageReady: nil, verified: nil))
        let stageInspection = try stageReady.map {
            try ProjectFileWriteRecoveryRecordCodec.inspectStageReady($0.bytes)
        }
        return RecoveryAppGraph(
            baseline: baseline, proposal: proposal,
            sourceContract: sourceContract, anchorObject: anchor,
            stageReadyObject: stageReady, verifiedObject: nil,
            anchor: anchorValue, stageReady: stageInspection, verified: nil,
            appCleanupPrefix: nil, fingerprint: fingerprint(orderedObjects))
    }

    fileprivate static func profileLeaf(_ profileID: UUID) throws -> Data {
        let value = profileID.uuidString.lowercased()
        guard UUID(uuidString: value)?.uuidString.lowercased() == value else {
            throw ProjectFileWriteRecoveryStoreError.invalidProfile
        }
        return Data(value.utf8)
    }

    private static func openOrCreatePrivateDirectory(
        parent: Int32,
        name: Data,
        budget: ProjectResourceBudget,
        checkpoint: @Sendable (ProjectFileWriteRecoveryStoreBoundary) throws -> Void,
        create: ProjectFileWriteRecoveryStoreBoundary,
        syncChild: ProjectFileWriteRecoveryStoreBoundary,
        syncParent: ProjectFileWriteRecoveryStoreBoundary
    ) throws -> RecoveryDescriptor {
        if let existing = try RecoveryDescriptor.openOptionalDirectory(
            parent: parent, name: name, budget: budget) {
            guard try isPrivateDirectory(existing.descriptor) else {
                existing.close(); throw ProjectFileWriteRecoveryStoreError.changed
            }
            return existing
        }
        try checkpoint(create)
        let result = try withName(name) { pointer in try ProjectFileWriteMutationScope.perform({ Darwin.mkdirat(parent, pointer, 0o700) }) }
        guard result == 0 else {
            if errno == EEXIST {
                guard let existing = try RecoveryDescriptor.openOptionalDirectory(
                    parent: parent, name: name, budget: budget),
                      try isPrivateDirectory(existing.descriptor) else {
                    throw ProjectFileWriteRecoveryStoreError.changed
                }
                return existing
            }
            throw failure()
        }
        let created = try RecoveryDescriptor.openDirectory(
            parent: parent, name: name, budget: budget)
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fchmod(created.descriptor, 0o700) }) == 0,
              try isPrivateDirectory(created.descriptor) else {
            created.close(); throw failure()
        }
        try checkpoint(syncChild)
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(created.descriptor) }) == 0 else {
            created.close(); throw failure()
        }
        try checkpoint(syncParent)
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(parent) }) == 0 else {
            created.close(); throw failure()
        }
        return created
    }

    private static func openOrCreatePrivateLock(
        parent: Int32,
        name: Data,
        budget: ProjectResourceBudget,
        checkpoint: @Sendable (ProjectFileWriteRecoveryStoreBoundary) throws -> Void
    ) throws -> RecoveryDescriptor {
        do {
            try checkpoint(.createLock)
            let created = try RecoveryDescriptor.createExclusiveFile(
                parent: parent, name: name, mode: 0o600, budget: budget)
            guard try ProjectFileWriteMutationScope.perform({ Darwin.fchmod(created.descriptor, 0o600) }) == 0,
                  try isPrivateLock(created.descriptor) else {
                created.close(); throw failure()
            }
            try checkpoint(.syncLockFile)
            guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(created.descriptor) }) == 0 else {
                created.close(); throw failure()
            }
            try checkpoint(.syncProfileAfterLock)
            guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(parent) }) == 0 else {
                created.close(); throw failure()
            }
            return created
        } catch ProjectFileWriteRecoveryStoreError.retained {
            let existing = try RecoveryDescriptor.openLock(
                parent: parent, name: name, budget: budget)
            guard try isPrivateLock(existing.descriptor) else {
                existing.close(); throw ProjectFileWriteRecoveryStoreError.changed
            }
            return existing
        }
    }

    static func identity(_ descriptor: Int32) throws
        -> ProjectFileWriteRecoveryIdentityV1 {
        var metadata = Darwin.stat()
        guard Darwin.fstat(descriptor, &metadata) == 0 else { throw failure() }
        return identity(metadata)
    }

    fileprivate static func optionalIdentity(parent: Int32, name: Data) throws
        -> ProjectFileWriteRecoveryIdentityV1? {
        var metadata = Darwin.stat()
        let result = try withName(name) {
            Darwin.fstatat(parent, $0, &metadata, AT_SYMLINK_NOFOLLOW)
        }
        guard result == 0 else {
            if errno == ENOENT { return nil }
            throw failure()
        }
        return identity(metadata)
    }

    private static func identity(_ metadata: Darwin.stat)
        -> ProjectFileWriteRecoveryIdentityV1 {
        let kind: ProjectFileWriteRecoveryObjectKind
        switch metadata.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFREG): kind = .regular
        case mode_t(S_IFDIR): kind = .directory
        case mode_t(S_IFLNK): kind = .symlink
        default: kind = .other
        }
        return ProjectFileWriteRecoveryIdentityV1(
            device: UInt64(metadata.st_dev), inode: UInt64(metadata.st_ino),
            generation: UInt64(metadata.st_gen), kind: kind,
            linkCount: UInt64(metadata.st_nlink), owner: UInt64(metadata.st_uid),
            group: UInt64(metadata.st_gid),
            permissions: UInt64(metadata.st_mode & 0o7777),
            flags: UInt64(metadata.st_flags))
    }

    static func identity(parent: Int32, name: Data) throws
        -> ProjectFileWriteRecoveryIdentityV1 {
        var metadata = Darwin.stat()
        let result = try withName(name) {
            Darwin.fstatat(parent, $0, &metadata, AT_SYMLINK_NOFOLLOW)
        }
        guard result == 0 else { throw failure() }
        return identity(metadata)
    }

    private static func isPrivateDirectory(_ descriptor: Int32) throws -> Bool {
        privateDirectoryIdentityIsValid(try identity(descriptor))
    }

    static func privateDirectoryIdentityIsValid(
        _ value: ProjectFileWriteRecoveryIdentityV1
    ) -> Bool {
        liveDirectoryIdentityIsValid(value)
            && value.owner == UInt64(geteuid())
            && value.permissions == 0o700 && value.flags == 0
    }

    static func liveDirectoryIdentityIsValid(
        _ value: ProjectFileWriteRecoveryIdentityV1
    ) -> Bool {
        value.kind == .directory
            && ProjectFileWriteRecoveryIdentityContinuity.validLinkCount(
                value.linkCount)
    }

    static func rootIdentityIsCurrent(
        expected: ProjectFileWriteRecoveryIdentityV1,
        actual: ProjectFileWriteRecoveryIdentityV1
    ) -> Bool {
        ProjectFileWriteRecoveryIdentityContinuity.directory(expected, actual)
    }

    fileprivate static func recoveryHierarchyIsCurrent(
        appRoot: URL,
        appIdentity: ProjectFileWriteRecoveryIdentityV1,
        recoveryIdentity: ProjectFileWriteRecoveryIdentityV1,
        profileIdentity: ProjectFileWriteRecoveryIdentityV1,
        lockIdentity: ProjectFileWriteRecoveryIdentityV1,
        profileLeaf: Data,
        budget: ProjectResourceBudget
    ) throws -> Bool {
        let currentApp = try RecoveryDescriptor.open(url: appRoot, budget: budget)
        guard privateDirectoryIdentityIsValid(try identity(currentApp.descriptor)),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                appIdentity, try identity(currentApp.descriptor)),
              let currentRecovery = try RecoveryDescriptor.openOptionalDirectory(
                parent: currentApp.descriptor, name: recoveryLeaf, budget: budget)
        else { currentApp.close(); return false }
        currentApp.close()
        guard privateDirectoryIdentityIsValid(
                try identity(currentRecovery.descriptor)),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                recoveryIdentity, try identity(currentRecovery.descriptor)),
              let currentProfile = try RecoveryDescriptor.openOptionalDirectory(
                parent: currentRecovery.descriptor, name: profileLeaf,
                budget: budget)
        else { currentRecovery.close(); return false }
        currentRecovery.close()
        guard privateDirectoryIdentityIsValid(
                try identity(currentProfile.descriptor)),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                profileIdentity, try identity(currentProfile.descriptor)),
              let currentLock = try optionalIdentity(
                parent: currentProfile.descriptor, name: lockLeaf)
        else { currentProfile.close(); return false }
        currentProfile.close()
        return privateLockIdentityIsValid(currentLock)
            && ProjectFileWriteRecoveryIdentityContinuity.regular(
                lockIdentity, currentLock)
    }

    private static func isPrivateLock(_ descriptor: Int32) throws -> Bool {
        privateLockIdentityIsValid(try identity(descriptor))
    }

    private static func privateLockIdentityIsValid(
        _ value: ProjectFileWriteRecoveryIdentityV1
    ) -> Bool {
        value.kind == .regular && value.linkCount == 1
            && value.owner == UInt64(geteuid()) && value.permissions == 0o600
            && value.flags == 0
    }

    private static func acquireLock(_ descriptor: Int32) throws -> Bool {
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return true }
        let saved = errno
        if saved == EWOULDBLOCK || saved == EAGAIN { return false }
        errno = saved
        throw failure()
    }

    fileprivate static func names(_ descriptor: Int32, maximum: Int,
                              budget: ProjectResourceBudget) throws -> Set<Data> {
        let reservation: ProjectResourceBudget.Reservation
        do { reservation = try budget.reserve([.init(.fileDescriptor)]) }
        catch { throw ProjectFileWriteRecoveryStoreError.descriptorLimit }
        let duplicate = Darwin.openat(
            descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard duplicate >= 0 else {
            reservation.release(); throw failure()
        }
        guard let directory = Darwin.fdopendir(duplicate) else {
            Darwin.close(duplicate); reservation.release(); throw failure()
        }
        defer { Darwin.closedir(directory); reservation.release() }
        var result = Set<Data>()
        errno = 0
        while let entry = Darwin.readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: UInt8.self, capacity: Int(entry.pointee.d_namlen)) {
                    Data(bytes: $0, count: Int(entry.pointee.d_namlen))
                }
            }
            if name == Data(".".utf8) || name == Data("..".utf8) { continue }
            guard result.count < maximum, result.insert(name).inserted else {
                throw ProjectFileWriteRecoveryStoreError.retained
            }
        }
        guard errno == 0 else { throw failure() }
        return result
    }

    fileprivate static func withName<T>(
        _ name: Data, _ body: (UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        _ = try ProjectRawName(bytes: name)
        let terminated = name.map { CChar(bitPattern: $0) } + [0]
        return try terminated.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }

    static func withTwoNames<T>(
        _ first: Data,
        _ second: Data,
        _ body: (UnsafePointer<CChar>, UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        try withName(first) { firstPointer in
            try withName(second) { secondPointer in
                try body(firstPointer, secondPointer)
            }
        }
    }

    static func failure() -> ProjectFileWriteRecoveryStoreError {
        switch errno {
        case EMFILE, ENFILE: .descriptorLimit
        case EWOULDBLOCK, EAGAIN: .busy
        default: .system
        }
    }

    fileprivate static func isLocalAPFS(_ descriptor: Int32) throws -> Bool {
        var value = statfs()
        guard Darwin.fstatfs(descriptor, &value) == 0 else { throw failure() }
        let type = withUnsafeBytes(of: value.f_fstypename) {
            Data($0.prefix { $0 != 0 })
        }
        return type == Data("apfs".utf8) && value.f_flags & UInt32(MNT_LOCAL) != 0
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func fingerprint(
        _ objects: [(Data, ProjectFileWriteRecoveryObject)]
    ) -> Data {
        var digest = SHA256()
        for (name, object) in objects {
            var nameCount = UInt64(name.count).bigEndian
            withUnsafeBytes(of: &nameCount) { digest.update(data: Data($0)) }
            digest.update(data: name)
            let fields = [
                object.identity.device, object.identity.inode,
                object.identity.generation, object.identity.linkCount,
                object.identity.owner, object.identity.group,
                object.identity.permissions, object.identity.flags,
                UInt64(object.bytes.count),
            ]
            fields.withUnsafeBytes { digest.update(data: Data($0)) }
            digest.update(data: object.bytes)
        }
        return Data(digest.finalize())
    }

    fileprivate static func slotsMatch(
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

    fileprivate static func projectsMatch(
        _ left: ProjectFileWriteRecoveryProjectV1,
        _ right: ProjectFileWriteRecoveryProjectV1
    ) -> Bool {
        ProjectFileWriteRecoveryIdentityContinuity.directory(
            left.rootIdentity, right.rootIdentity)
            && ProjectFileWriteRecoveryIdentityContinuity.directory(
                left.transactionDirectoryIdentity,
                right.transactionDirectoryIdentity)
    }

    fileprivate static func readObject(
        parent: Int32, name: Data, maximum: Int,
        budget: ProjectResourceBudget
    ) throws -> ProjectFileWriteRecoveryObject {
        let named = try identity(parent: parent, name: name)
        let file = try RecoveryDescriptor.openRegularFile(
            parent: parent, name: name, budget: budget)
        defer { file.close() }
        let before = try identity(file.descriptor)
        guard before == named, before.kind == .regular, before.linkCount == 1,
              before.owner == UInt64(geteuid()), before.permissions == 0o600,
              before.flags == 0 else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let bytes = try readExact(file.descriptor, maximum: maximum)
        guard try identity(file.descriptor) == before,
              try identity(parent: parent, name: name) == before else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        return ProjectFileWriteRecoveryObject(identity: before, bytes: bytes)
    }

    fileprivate static func readPayloadObject(
        parent: Int32, name: Data, maximum: Int,
        budget: ProjectResourceBudget
    ) throws -> ProjectFileWriteRecoveryObject {
        let named = try identity(parent: parent, name: name)
        let file = try RecoveryDescriptor.openRegularFile(
            parent: parent, name: name, budget: budget)
        defer { file.close() }
        let object = try readPayloadObject(descriptor: file.descriptor, maximum: maximum)
        guard object.identity == named,
              try identity(parent: parent, name: name) == object.identity else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        return object
    }

    fileprivate static func readPayloadObject(
        descriptor: Int32, maximum: Int
    ) throws -> ProjectFileWriteRecoveryObject {
        let before = try identity(descriptor)
        guard before.kind == .regular, before.linkCount == 1,
              before.owner == UInt64(geteuid()), before.flags == 0 else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let bytes = try readExact(descriptor, maximum: maximum)
        guard try identity(descriptor) == before else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        return ProjectFileWriteRecoveryObject(identity: before, bytes: bytes)
    }

    fileprivate static func matches(
        _ object: ProjectFileWriteRecoveryObject,
        identity: ProjectFileWriteRecoveryIdentityV1,
        payload: ProjectFileWriteRecoveryPayloadLinkV1
    ) -> Bool {
        ProjectFileWriteRecoveryIdentityContinuity.regular(
            identity, object.identity)
            && payload.byteCount == UInt64(object.bytes.count)
            && payload.sha256 == sha256(object.bytes)
    }

    fileprivate static func matches(
        _ object: ProjectFileWriteRecoveryObject,
        link: ProjectFileWriteRecoveryRecordLinkV1
    ) -> Bool {
        ProjectFileWriteRecoveryIdentityContinuity.regular(
            link.identity, object.identity)
            && link.sha256 == sha256(object.bytes)
    }

    fileprivate static func writeImmutable(
        parent: Int32,
        name: Data,
        bytes: Data,
        maximum: Int,
        budget: ProjectResourceBudget,
        checkpoint: @Sendable (ProjectFileWriteRecoveryStoreBoundary) throws -> Void,
        create: ProjectFileWriteRecoveryStoreBoundary,
        write: ProjectFileWriteRecoveryStoreBoundary,
        syncFile: ProjectFileWriteRecoveryStoreBoundary,
        syncParent: ProjectFileWriteRecoveryStoreBoundary
    ) throws -> ProjectFileWriteRecoveryObject {
        guard bytes.count <= maximum else {
            throw ProjectFileWriteRecoveryStoreError.unsupported
        }
        try checkpoint(create)
        let file = try RecoveryDescriptor.createExclusiveFile(
            parent: parent, name: name, mode: 0o600, budget: budget)
        do {
            guard try ProjectFileWriteMutationScope.perform({ Darwin.fchmod(file.descriptor, 0o600) }) == 0 else { throw failure() }
            try checkpoint(write)
            try writeAll(bytes, to: file.descriptor)
            let identity = try self.identity(file.descriptor)
            guard identity.kind == .regular, identity.linkCount == 1,
                  identity.owner == UInt64(geteuid()),
                  identity.permissions == 0o600, identity.flags == 0 else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            try checkpoint(syncFile)
            guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(file.descriptor) }) == 0 else { throw failure() }
            file.close()
            try checkpoint(syncParent)
            guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(parent) }) == 0 else { throw failure() }
            return ProjectFileWriteRecoveryObject(identity: identity, bytes: bytes)
        } catch {
            file.close()
            throw error
        }
    }

    fileprivate static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let result = try ProjectFileWriteMutationScope.perform { Darwin.write(
                    descriptor, bytes.baseAddress!.advanced(by: written),
                    bytes.count - written) }
                if result < 0, errno == EINTR { continue }
                guard result > 0 else { throw failure() }
                written += result
            }
        }
    }

    static func readExact(_ descriptor: Int32, maximum: Int) throws -> Data {
        var before = Darwin.stat()
        guard Darwin.fstat(descriptor, &before) == 0,
              before.st_size >= 0, before.st_size <= maximum else {
            throw before.st_size > maximum
                ? ProjectFileWriteRecoveryStoreError.unsupported
                : failure()
        }
        let count = Int(before.st_size)
        var result = Data(count: count)
        var offset = 0
        try result.withUnsafeMutableBytes { bytes in
            while offset < count {
                let readCount = Darwin.pread(
                    descriptor, bytes.baseAddress!.advanced(by: offset),
                    count - offset, off_t(offset))
                if readCount < 0, errno == EINTR { continue }
                guard readCount > 0 else { throw failure() }
                offset += readCount
            }
        }
        var after = Darwin.stat()
        guard Darwin.fstat(descriptor, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_gen == after.st_gen, before.st_size == after.st_size,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        return result
    }
}

final class ProjectFileWriteRecoverySession: @unchecked Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    let profileID: UUID
    private let appRoot: URL
    private let appIdentity: ProjectFileWriteRecoveryIdentityV1
    private let profileIdentity: ProjectFileWriteRecoveryIdentityV1
    fileprivate let app: RecoveryDescriptor
    fileprivate let recovery: RecoveryDescriptor
    fileprivate let profile: RecoveryDescriptor
    fileprivate let lockDescriptor: RecoveryDescriptor
    fileprivate let processGate: RecoveryProcessGate.Token
    fileprivate let budget: ProjectResourceBudget
    fileprivate let storeID: UUID
    fileprivate let stageWorker: ProjectFileWriteStageWorker
    fileprivate let exchanger: any ProjectFileWriteDescriptorExchanging
    fileprivate let stageCheckpoint:
        @Sendable (ProjectFileWriteRecoveryStageBoundary) throws -> Void
    fileprivate let checkpoint:
        @Sendable (ProjectFileWriteRecoveryStoreBoundary) throws -> Void
    private let condition = NSCondition()
    private let lifecycleThreadKey =
        "Fusion.ProjectFileWriteRecoverySession.\(UUID().uuidString)"
    private var closeRequested = false
    private var cleanupClaimed = false
    private var cleanupComplete = false
    private var activeUses = 0
    private var selectionIssued = false
    private var armStarted = false
    private var stagePreparationStarted = false
    private var stageContinuationSealed = false
    private var commitStarted = false
    private let recoveryIdentity: ProjectFileWriteRecoveryIdentityV1
    private let lockIdentity: ProjectFileWriteRecoveryIdentityV1
    private let finalizationCheckpoint: @Sendable (ProjectFileWriteFinalizationBoundary) throws -> Void
    private var currentFinalization: ProjectFileWriteRecoveryObject?
    private var active: RecoveryDescriptor?

    fileprivate init(profileID: UUID, appRoot: URL,
                     appIdentity: ProjectFileWriteRecoveryIdentityV1,
                     profileIdentity: ProjectFileWriteRecoveryIdentityV1,
                     app: RecoveryDescriptor,
                     recovery: RecoveryDescriptor, profile: RecoveryDescriptor,
                     lock: RecoveryDescriptor,
                     processGate: RecoveryProcessGate.Token,
                     budget: ProjectResourceBudget,
                     storeID: UUID,
                     stageWorker: ProjectFileWriteStageWorker,
                     exchanger: any ProjectFileWriteDescriptorExchanging,
                     currentFinalization: ProjectFileWriteRecoveryObject?,
                     recoveryIdentity: ProjectFileWriteRecoveryIdentityV1,
                     lockIdentity: ProjectFileWriteRecoveryIdentityV1,
                     finalizationCheckpoint: @escaping @Sendable (ProjectFileWriteFinalizationBoundary) throws -> Void,
                     stageCheckpoint: @escaping @Sendable
                        (ProjectFileWriteRecoveryStageBoundary) throws -> Void,
                     checkpoint: @escaping @Sendable
                        (ProjectFileWriteRecoveryStoreBoundary) throws -> Void) {
        self.appRoot = appRoot; self.appIdentity = appIdentity
        self.profileIdentity = profileIdentity
        self.profileID = profileID; self.app = app; self.recovery = recovery
        self.profile = profile; lockDescriptor = lock
        self.processGate = processGate; self.budget = budget
        self.storeID = storeID; self.stageWorker = stageWorker
        self.exchanger = exchanger
        self.currentFinalization = currentFinalization
        self.recoveryIdentity = recoveryIdentity; self.lockIdentity = lockIdentity
        self.finalizationCheckpoint = finalizationCheckpoint
        self.stageCheckpoint = stageCheckpoint
        self.checkpoint = checkpoint
    }

    func projectSelectionRequest(
        expectedRootIdentity: ProjectFileWriteRecoveryIdentityV1,
        scoping: any ProjectFileWriteRecoverySecurityScoping
            = ProjectFileWriteRecoveryURLSecurityScoping()
    ) throws -> ProjectFileWriteRecoveryProjectSelectionRequest {
        condition.lock(); defer { condition.unlock() }
        guard !closeRequested, !selectionIssued, !armStarted else {
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        selectionIssued = true
        return ProjectFileWriteRecoveryProjectSelectionRequest(
            binding: .arming(storeID: storeID, profileID: profileID),
            expectedRootIdentity: expectedRootIdentity,
            scoping: scoping, budget: budget)
    }

    func arm(
        _ input: ProjectFileWriteRecoveryAttemptInput,
        using projectGrant: ProjectFileWriteRecoveryProjectGrant
    ) throws -> ProjectFileWriteRecoveryArmedAttempt {
        condition.lock()
        guard !closeRequested, selectionIssued, !armStarted else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        armStarted = true
        activeUses += 1
        condition.unlock()
        markCurrentThreadLifecycle(entering: true)
        defer { finishUse() }

        guard projectGrant.matches(
                .arming(storeID: storeID, profileID: profileID)) else {
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }

        guard input.baseline.count <= 1_048_576,
              input.proposal.count <= 1_048_576 else {
            throw ProjectFileWriteRecoveryStoreError.unsupported
        }
        let contract: ProjectFileWriteSourceContract
        do { contract = try ProjectFileWriteSourceContractCodec.decode(input.sourceContract) }
        catch { throw ProjectFileWriteRecoveryStoreError.unsupported }
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                input.projectRootIdentity, projectGrant.rootIdentity),
              input.sourceIdentity.kind == .regular,
              input.sourceIdentity.linkCount == 1,
              input.sourceIdentity.device == input.projectRootIdentity.device,
              ProjectFileWriteRecoveryStore.liveDirectoryIdentityIsValid(
                input.sourceParentIdentity),
              input.sourceParentIdentity.device == input.projectRootIdentity.device,
              input.sourceIdentity.permissions == UInt64(contract.metadata.mode),
              input.sourceIdentity.owner == UInt64(contract.metadata.owner),
              input.sourceIdentity.group == UInt64(contract.metadata.group),
              input.sourceIdentity.flags == UInt64(contract.metadata.flags) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        try projectGrant.revalidateRoot(expected: input.projectRootIdentity)
        let ancestry = try projectGrant.validateSource(
            contract: contract, expectedSource: input.sourceIdentity,
            expectedParent: input.sourceParentIdentity, baseline: input.baseline)
        try checkpoint(.preflightProjectNamespace)
        try projectGrant.preflightAbsent(transactionID: input.transactionID)

        try checkpoint(.createActive)
        let result = try ProjectFileWriteRecoveryStore.withName(Data("active".utf8)) { pointer in
            try ProjectFileWriteMutationScope.perform({ Darwin.mkdirat(profile.descriptor, pointer, 0o700) })
        }
        guard result == 0 else {
            throw errno == EEXIST
                ? ProjectFileWriteRecoveryStoreError.retained
                : ProjectFileWriteRecoveryStore.failure()
        }
        let active = try RecoveryDescriptor.openDirectory(
            parent: profile.descriptor, name: Data("active".utf8), budget: budget)
        self.active = active
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fchmod(active.descriptor, 0o700) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
        try checkpoint(.syncActive)
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(active.descriptor) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
        try checkpoint(.syncProfileAfterActive)
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(profile.descriptor) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }

        let baseline = try ProjectFileWriteRecoveryStore.writeImmutable(
            parent: active.descriptor,
            name: Data(ProjectFileWriteRecoveryRecordCodec.baselineLeaf.utf8),
            bytes: input.baseline, maximum: 1_048_576, budget: budget,
            checkpoint: checkpoint, create: .createBaseline,
            write: .writeBaseline, syncFile: .syncBaselineFile,
            syncParent: .syncActiveAfterBaseline)
        let proposal = try ProjectFileWriteRecoveryStore.writeImmutable(
            parent: active.descriptor,
            name: Data(ProjectFileWriteRecoveryRecordCodec.proposalLeaf.utf8),
            bytes: input.proposal, maximum: 1_048_576, budget: budget,
            checkpoint: checkpoint, create: .createProposal,
            write: .writeProposal, syncFile: .syncProposalFile,
            syncParent: .syncActiveAfterProposal)
        let sourceContract = try ProjectFileWriteRecoveryStore.writeImmutable(
            parent: active.descriptor,
            name: Data(ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf.utf8),
            bytes: input.sourceContract,
            maximum: ProjectFileWriteSourceContractCodec.maximumEncodedByteCount,
            budget: budget, checkpoint: checkpoint,
            create: .createSourceContract, write: .writeSourceContract,
            syncFile: .syncSourceContractFile,
            syncParent: .syncActiveAfterSourceContract)

        let activeBeforeAnchor = try ProjectFileWriteRecoveryStore.identity(active.descriptor)
        let activeIdentity = activeBeforeAnchor
        let recoveryIdentity = try ProjectFileWriteRecoveryStore.identity(recovery.descriptor)
        let lockIdentity = try ProjectFileWriteRecoveryStore.identity(lockDescriptor.descriptor)
        let transaction = ProjectFileWriteRecoveryTransactionV1(
            attemptID: input.attemptID.uuidString.lowercased(),
            profileID: profileID.uuidString.lowercased(),
            transactionID: input.transactionID.uuidString.lowercased())
        let copies = ProjectFileWriteRecoveryCopiesV1(
            baseline: Self.copy(baseline,
                leaf: ProjectFileWriteRecoveryRecordCodec.baselineLeaf),
            proposal: Self.copy(proposal,
                leaf: ProjectFileWriteRecoveryRecordCodec.proposalLeaf),
            sourceContract: Self.copy(sourceContract,
                leaf: ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf))
        let anchorValue = ProjectFileWriteAnchorV1(
            schemaVersion: 1, recordKind: "anchor", transaction: transaction,
            slot: ProjectFileWriteRecoverySlotV1(
                recoveryRootIdentity: recoveryIdentity,
                lockIdentity: lockIdentity, activeIdentity: activeIdentity,
                slotGeneration: UUID().uuidString.lowercased()),
            project: ProjectFileWriteAnchorProjectV1(
                rootIdentity: input.projectRootIdentity),
            source: ProjectFileWriteAnchorSourceV1(
                originalIdentity: input.sourceIdentity,
                parentIdentity: input.sourceParentIdentity),
            namespace: ProjectFileWriteAnchorNamespaceV1(
                namespaceVersion: 1,
                transactionID: input.transactionID.uuidString.lowercased()),
            copies: copies, projectMutationMayFollowOrHaveOccurred: true)
        let anchorBytes = try ProjectFileWriteRecoveryRecordCodec.encode(anchorValue)
        let anchor = try ProjectFileWriteRecoveryStore.writeImmutable(
            parent: active.descriptor,
            name: Data(ProjectFileWriteRecoveryRecordCodec.anchorLeaf.utf8),
            bytes: anchorBytes,
            maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
            budget: budget, checkpoint: checkpoint,
            create: .createAnchor, write: .writeAnchor,
            syncFile: .syncAnchorFile, syncParent: .syncActiveAfterAnchor)
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                activeIdentity,
                try ProjectFileWriteRecoveryStore.identity(active.descriptor)) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        try checkpoint(.syncProfileAfterAnchor)
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(profile.descriptor) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
        try checkpoint(.syncRecoveryAfterAnchor)
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(recovery.descriptor) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
        try checkpoint(.syncAppAfterAnchor)
        guard try ProjectFileWriteMutationScope.perform({ Darwin.fsync(app.descriptor) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }

        let namespaceSlot = ProjectFileWriteRecoverySlotV1(
            recoveryRootIdentity:
                try ProjectFileWriteRecoveryStore.identity(recovery.descriptor),
            lockIdentity:
                try ProjectFileWriteRecoveryStore.identity(lockDescriptor.descriptor),
            activeIdentity:
                try ProjectFileWriteRecoveryStore.identity(active.descriptor),
            slotGeneration: anchorValue.slot.slotGeneration)
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                anchorValue.slot.recoveryRootIdentity,
                namespaceSlot.recoveryRootIdentity),
              ProjectFileWriteRecoveryIdentityContinuity.regular(
                anchorValue.slot.lockIdentity, namespaceSlot.lockIdentity),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                anchorValue.slot.activeIdentity, namespaceSlot.activeIdentity) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }

        let namespace = try projectGrant.createNamespace(
            transaction: transaction,
            slot: namespaceSlot,
            anchor: anchor,
            expectedProjectRootIdentity: input.projectRootIdentity,
            checkpoint: checkpoint)
        return ProjectFileWriteRecoveryArmedAttempt(
            classification: .namespaceReadyPreStage,
            owner: ProjectFileWriteRecoveryArmedOwner(
                session: self,
                projectGrant: projectGrant,
                context: ProjectFileWriteArmedRecoveryContext(
                    input: input, contract: contract, transaction: transaction,
                    copies: copies, baseline: baseline, proposal: proposal,
                    sourceContract: sourceContract,
                    anchorValue: anchorValue, anchor: anchor,
                    namespaceValue: namespace.value,
                    namespace: namespace.object,
                ancestry: ancestry)))
    }

    func withSelectedProjectGrant(
        _ selectedProjectGrant: ProjectFileWriteProjectGrant,
        _ body: (ProjectFileWriteRecoveryProjectGrant) throws -> Void
    ) throws {
        condition.lock()
        guard !closeRequested, !selectionIssued, !armStarted else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        selectionIssued = true
        condition.unlock()
        try selectedProjectGrant.withRecoveryProjectGrant(
            binding: .arming(storeID: storeID, profileID: profileID),
            body)
    }

    fileprivate func withStagePreparation<T>(_ body: () throws -> T) throws -> T {
        condition.lock()
        guard !closeRequested, armStarted, !stagePreparationStarted,
              active != nil else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        stagePreparationStarted = true
        activeUses += 1
        condition.unlock()
        markCurrentThreadLifecycle(entering: true)
        defer { finishUse() }
        return try body()
    }

    fileprivate func withPreparedCommit<T>(_ body: () throws -> T) throws -> T {
        condition.lock()
        guard !closeRequested, stageContinuationSealed, !commitStarted,
              stagePreparationStarted, active != nil else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        commitStarted = true
        activeUses += 1
        condition.unlock()
        markCurrentThreadLifecycle(entering: true)
        defer { finishUse() }
        return try body()
    }

    fileprivate func publishStageReady(
        context: ProjectFileWriteArmedRecoveryContext,
        prepared: ProjectFileWritePreparedStageContext
    ) throws -> ProjectFileWriteRecoveryObject {
        guard let active else {
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        let baselineName = Data(
            ProjectFileWriteRecoveryRecordCodec.baselineLeaf.utf8)
        let proposalName = Data(
            ProjectFileWriteRecoveryRecordCodec.proposalLeaf.utf8)
        let sourceContractName = Data(
            ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf.utf8)
        let anchorName = Data(ProjectFileWriteRecoveryRecordCodec.anchorLeaf.utf8)
        let expectedNames = Set([
            baselineName, proposalName, sourceContractName, anchorName,
        ])
        let liveNames = try ProjectFileWriteRecoveryStore.names(
            active.descriptor, maximum: 7, budget: budget)
        guard liveNames == expectedNames,
              try ProjectFileWriteRecoveryStore.readPayloadObject(
                parent: active.descriptor, name: baselineName,
                maximum: 1_048_576, budget: budget) == context.baseline,
              try ProjectFileWriteRecoveryStore.readPayloadObject(
                parent: active.descriptor, name: proposalName,
                maximum: 1_048_576, budget: budget) == context.proposal,
              try ProjectFileWriteRecoveryStore.readPayloadObject(
                parent: active.descriptor, name: sourceContractName,
                maximum: ProjectFileWriteSourceContractCodec.maximumEncodedByteCount,
                budget: budget) == context.sourceContract else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let currentAnchor = try ProjectFileWriteRecoveryStore.readObject(
            parent: active.descriptor,
            name: anchorName,
            maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
            budget: budget)
        guard currentAnchor == context.anchor else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let currentSlot = ProjectFileWriteRecoverySlotV1(
            recoveryRootIdentity:
                try ProjectFileWriteRecoveryStore.identity(recovery.descriptor),
            lockIdentity:
                try ProjectFileWriteRecoveryStore.identity(lockDescriptor.descriptor),
            activeIdentity:
                try ProjectFileWriteRecoveryStore.identity(active.descriptor),
            slotGeneration: context.anchorValue.slot.slotGeneration)
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                context.anchorValue.slot.recoveryRootIdentity,
                currentSlot.recoveryRootIdentity),
              ProjectFileWriteRecoveryIdentityContinuity.regular(
                context.anchorValue.slot.lockIdentity,
                currentSlot.lockIdentity),
              ProjectFileWriteRecoveryIdentityContinuity.directory(
                context.anchorValue.slot.activeIdentity,
                currentSlot.activeIdentity) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let input = ProjectFileWriteStageReadyPublicationInput(
            transaction: context.transaction,
            slot: currentSlot,
            anchorLink: ProjectFileWriteRecoveryRecordLinkV1(
                identity: currentAnchor.identity,
                leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf,
                sha256: ProjectFileWriteRecoveryStore.sha256(currentAnchor.bytes)),
            namespaceReadyLink: ProjectFileWriteRecoveryRecordLinkV1(
                identity: context.namespace.identity,
                leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf,
                sha256: ProjectFileWriteRecoveryStore.sha256(context.namespace.bytes)),
            project: prepared.project,
            stageIdentity: prepared.stage.identity,
            stagePayload: prepared.stage.payload,
            sourceContractPayload: context.copies.sourceContract.payload)
        let bytes = try ProjectFileWriteRecoveryRecordCodec
            .encodeSealedStageReady(input)
        let object = try publishStageReadyBytes(bytes, active: active)
        guard try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
            ProjectFileWriteRecoveryGraphObjects(
                baseline: context.baseline,
                proposal: context.proposal,
                sourceContract: context.sourceContract,
                anchor: currentAnchor,
                namespaceReady: context.namespace,
                stageReady: object,
                verified: nil)) == .stageReadyPreCommit else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        return object
    }

    private func profileEvidenceIsCurrent(expectActive: Bool = true, allowTemporary: Bool = false) throws -> Bool {
        guard try ProjectFileWriteRecoveryStore.recoveryHierarchyIsCurrent(
            appRoot: appRoot, appIdentity: appIdentity, recoveryIdentity: recoveryIdentity,
            profileIdentity: profileIdentity, lockIdentity: lockIdentity,
            profileLeaf: ProjectFileWriteRecoveryStore.profileLeaf(profileID), budget: budget) else { return false }
        var expected = Set([ProjectFileWriteRecoveryStore.lockLeaf])
        if expectActive { expected.insert(ProjectFileWriteRecoveryStore.activeLeaf) }
        if allowTemporary { expected.insert(Data(ProjectFileWriteFinalizationCodec.nextLeaf.utf8)) }
        if let currentFinalization {
            expected.insert(Data(ProjectFileWriteFinalizationCodec.currentLeaf.utf8))
            guard try ProjectFileWriteRecoveryStore.readObject(
                parent: profile.descriptor, name: Data(ProjectFileWriteFinalizationCodec.currentLeaf.utf8),
                maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount,
                budget: budget) == currentFinalization else { return false }
        }
        return try ProjectFileWriteRecoveryStore.names(profile.descriptor, maximum: 5, budget: budget) == expected
    }

    private func publishFinalization(_ bytes: Data,
        state: ProjectFileWriteFinalizationRecord.State) throws -> ProjectFileWriteRecoveryObject {
        let isPending = state == .pending
        let value = try ProjectFileWriteFinalizationCodec.decode(bytes)
        guard value.state == state,
              ProjectFileWriteRecoveryIdentityContinuity.directory(value.profileIdentity, profileIdentity) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let previous = currentFinalization
        guard value.predecessor?.identity == previous?.identity,
              value.predecessor?.sha256 == previous.map({ ProjectFileWriteRecoveryStore.sha256($0.bytes) }),
              try profileEvidenceIsCurrent(expectActive: isPending) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let nextName = Data(ProjectFileWriteFinalizationCodec.nextLeaf.utf8)
        let currentName = Data(ProjectFileWriteFinalizationCodec.currentLeaf.utf8)
        try finalizationCheckpoint(isPending ? .createPendingTemporary : .createCompletedTemporary)
        guard try profileEvidenceIsCurrent(expectActive: isPending) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let file = try RecoveryDescriptor.createExclusiveFile(parent: profile.descriptor,
            name: nextName, mode: 0o600, budget: budget)
        defer { file.close() }
        guard try performRecoveryMutation({ Darwin.fchmod(file.descriptor, 0o600) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
        let initialIdentity = try ProjectFileWriteRecoveryStore.identity(file.descriptor)
        try finalizationCheckpoint(isPending ? .writePendingTemporary : .writeCompletedTemporary)
        guard try profileEvidenceIsCurrent(expectActive: isPending, allowTemporary: true),
              try ProjectFileWriteRecoveryStore.identity(file.descriptor) == initialIdentity,
              try ProjectFileWriteRecoveryStore.identity(parent: profile.descriptor, name: nextName) == initialIdentity,
              try ProjectFileWriteRecoveryStore.readExact(file.descriptor,
                maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount).isEmpty else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = try performRecoveryWrite {
                    Darwin.write(file.descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw ProjectFileWriteRecoveryStore.failure() }
                offset += count
            }
        }
        let createdIdentity = try ProjectFileWriteRecoveryStore.identity(file.descriptor)
        let created = ProjectFileWriteRecoveryObject(identity: createdIdentity, bytes: bytes)
        guard createdIdentity.kind == .regular, createdIdentity.linkCount == 1,
              createdIdentity.owner == UInt64(geteuid()), createdIdentity.group == profileIdentity.group,
              createdIdentity.permissions == 0o600, createdIdentity.flags == 0,
              try ProjectFileWriteRecoveryStore.identity(parent: profile.descriptor, name: nextName) == createdIdentity,
              try ProjectFileWriteRecoveryStore.readExact(file.descriptor,
                maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount) == bytes else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        try finalizationCheckpoint(isPending ? .syncPendingTemporary : .syncCompletedTemporary)
        guard try profileEvidenceIsCurrent(expectActive: isPending, allowTemporary: true),
              try ProjectFileWriteRecoveryStore.identity(file.descriptor) == createdIdentity,
              try ProjectFileWriteRecoveryStore.identity(parent: profile.descriptor, name: nextName) == createdIdentity,
              try ProjectFileWriteRecoveryStore.readExact(file.descriptor,
                maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount) == bytes else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        guard try performRecoveryMutation({ Darwin.fsync(file.descriptor) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
        guard try ProjectFileWriteRecoveryStore.identity(file.descriptor) == createdIdentity,
              try ProjectFileWriteRecoveryStore.readExact(file.descriptor,
                maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount) == bytes else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        file.close()
        try finalizationCheckpoint(isPending ? .publishPending : .publishCompleted)
        guard try ProjectFileWriteRecoveryStore.readObject(parent: profile.descriptor, name: nextName,
                maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount, budget: budget) == created,
              try profileEvidenceIsCurrent(expectActive: isPending, allowTemporary: true) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let flags = UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
            | UInt32(previous == nil ? RENAME_EXCL : RENAME_SWAP)
        let renamed = try ProjectFileWriteRecoveryStore.withTwoNames(nextName, currentName) { next, current in
            try performRecoveryMutation {
                Darwin.renameatx_np(profile.descriptor, next, profile.descriptor, current, flags)
            }
        }
        guard renamed == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
        guard try ProjectFileWriteRecoveryStore.readObject(parent: profile.descriptor, name: currentName,
                maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount, budget: budget) == created else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        if let previous {
            guard try ProjectFileWriteRecoveryStore.readObject(parent: profile.descriptor, name: nextName,
                maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount, budget: budget) == previous else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
        }
        try finalizationCheckpoint(isPending ? .syncProfileAfterPending : .syncProfileAfterCompleted)
        guard try performRecoveryMutation({ Darwin.fsync(profile.descriptor) }) == 0 else {
            throw ProjectFileWriteRecoveryStore.failure()
        }
        if let previous {
            try finalizationCheckpoint(isPending ? .removePendingPredecessor : .removeCompletedPredecessor)
            var expectedNames = Set([ProjectFileWriteRecoveryStore.lockLeaf, currentName, nextName])
            if isPending { expectedNames.insert(ProjectFileWriteRecoveryStore.activeLeaf) }
            guard try ProjectFileWriteRecoveryStore.recoveryHierarchyIsCurrent(
                    appRoot: appRoot, appIdentity: appIdentity, recoveryIdentity: recoveryIdentity,
                    profileIdentity: profileIdentity, lockIdentity: lockIdentity,
                    profileLeaf: ProjectFileWriteRecoveryStore.profileLeaf(profileID), budget: budget),
                  try ProjectFileWriteRecoveryStore.names(profile.descriptor, maximum: 5, budget: budget) == expectedNames,
                  try ProjectFileWriteRecoveryStore.readObject(parent: profile.descriptor, name: nextName,
                    maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount, budget: budget) == previous,
                  try ProjectFileWriteRecoveryStore.readObject(parent: profile.descriptor, name: currentName,
                    maximum: ProjectFileWriteFinalizationCodec.maximumRecordByteCount, budget: budget) == created else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            guard try ProjectFileWriteRecoveryStore.withName(nextName, { name in
                try performRecoveryMutation { Darwin.unlinkat(profile.descriptor, name, 0) }
            }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
            try finalizationCheckpoint(isPending ? .syncProfileAfterPendingPredecessor : .syncProfileAfterCompletedPredecessor)
            guard try performRecoveryMutation({ Darwin.fsync(profile.descriptor) }) == 0 else {
                throw ProjectFileWriteRecoveryStore.failure()
            }
        }
        currentFinalization = created
        guard try profileEvidenceIsCurrent(expectActive: isPending) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        return created
    }

    fileprivate func finalizeVerified(context: ProjectFileWriteArmedRecoveryContext,
        prepared: ProjectFileWritePreparedStageContext,
        stageReady: ProjectFileWriteRecoveryObject, verified: ProjectFileWriteRecoveryObject,
        projectGrant: ProjectFileWriteRecoveryProjectGrant,
        permit: ProjectFileWriteCommitPermit) throws {
        try finalizationCheckpoint(.beforePendingPublication)
        let pending = try ProjectFileWriteFinalizationCodec.pending(verified: verified,
            profileIdentity: profileIdentity, predecessor: currentFinalization)
        _ = try publishFinalization(pending, state: .pending)
        let removals: [ProjectFileWriteFinalizationBoundary] = [
            .removeStage, .removeNamespaceReady, .removeTransaction,
            .removeBaseline, .removeProposal, .removeSourceContract,
            .removeAnchor, .removeStageReady, .removeVerified, .removeActive,
        ]
        let syncs: [ProjectFileWriteFinalizationBoundary] = [
            .syncAfterStageRemoval, .syncAfterNamespaceReadyRemoval, .syncAfterTransactionRemoval,
            .syncAfterBaselineRemoval, .syncAfterProposalRemoval, .syncAfterSourceContractRemoval,
            .syncAfterAnchorRemoval, .syncAfterStageReadyRemoval, .syncAfterVerifiedRemoval, .syncAfterActiveRemoval,
        ]
        let appObjects: [(String, ProjectFileWriteRecoveryObject)] = [
            (ProjectFileWriteRecoveryRecordCodec.baselineLeaf, context.baseline),
            (ProjectFileWriteRecoveryRecordCodec.proposalLeaf, context.proposal),
            (ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf, context.sourceContract),
            (ProjectFileWriteRecoveryRecordCodec.anchorLeaf, context.anchor),
            (ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf, stageReady),
            (ProjectFileWriteRecoveryRecordCodec.verifiedLeaf, verified),
        ]
        try projectGrant.withVerifiedCleanup {
            for prefix in 0..<10 {
                try finalizationCheckpoint(removals[prefix])
                try permit.validateRoot()
                try projectGrant.cleanupProjectPrefix(context: context, prepared: prepared,
                    prefix: prefix, removing: false, worker: stageWorker)
                try validateCleanupAppPrefix(context: context, objects: appObjects, prefix: prefix)
                if prefix < 3 {
                    try projectGrant.cleanupProjectPrefix(context: context, prepared: prepared,
                        prefix: prefix, removing: true, worker: stageWorker)
                } else {
                    guard let active else { throw ProjectFileWriteRecoveryStoreError.invalidState }
                    let parent = prefix == 9 ? profile.descriptor : active.descriptor
                    let leaf = prefix == 9 ? ProjectFileWriteRecoveryStore.activeLeaf : Data(appObjects[prefix - 3].0.utf8)
                    let flags = prefix == 9 ? AT_REMOVEDIR : 0
                    guard try ProjectFileWriteRecoveryStore.withName(leaf, { name in
                        try performRecoveryMutation { Darwin.unlinkat(parent, name, flags) }
                    }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
                }
                try finalizationCheckpoint(syncs[prefix])
                try permit.validateRoot()
                try projectGrant.cleanupProjectPrefix(context: context, prepared: prepared,
                    prefix: prefix + 1, removing: false, worker: stageWorker)
                try validateCleanupAppPrefix(context: context, objects: appObjects, prefix: prefix + 1)
                if prefix < 3 {
                    try projectGrant.syncProjectCleanupParent(context: context, prepared: prepared, removedStep: prefix + 1)
                } else {
                    let parent = prefix == 9 ? profile.descriptor : active!.descriptor
                    guard try performRecoveryMutation({ Darwin.fsync(parent) }) == 0 else {
                        throw ProjectFileWriteRecoveryStore.failure()
                    }
                }
            }
            // No completed bytes exist until all ten owning-parent syncs returned.
            guard let pending = currentFinalization else { throw ProjectFileWriteRecoveryStoreError.invalidState }
            do {
                try permit.validateRoot()
                try projectGrant.cleanupProjectPrefix(context: context, prepared: prepared,
                    prefix: 10, removing: false, worker: stageWorker)
                _ = try publishFinalization(ProjectFileWriteFinalizationCodec.completed(pending: pending), state: .completed)
                try permit.validateRoot()
                try projectGrant.cleanupProjectPrefix(context: context, prepared: prepared,
                    prefix: 10, removing: false, worker: stageWorker)
            } catch {
                throw ProjectFileWritePostCommitFailure.finalizationPublication
            }
        }
    }

    private func validateCleanupAppPrefix(context: ProjectFileWriteArmedRecoveryContext,
        objects: [(String, ProjectFileWriteRecoveryObject)], prefix: Int) throws {
        guard try profileEvidenceIsCurrent(expectActive: prefix < 10) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        guard prefix < 10 else { return }
        guard let active,
              ProjectFileWriteRecoveryIdentityContinuity.directory(context.anchorValue.slot.activeIdentity,
                try ProjectFileWriteRecoveryStore.identity(active.descriptor)),
              try ProjectFileWriteRecoveryStore.identity(parent: profile.descriptor,
                name: ProjectFileWriteRecoveryStore.activeLeaf) == ProjectFileWriteRecoveryStore.identity(active.descriptor) else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
        let removed = max(0, prefix - 3)
        let remaining = objects.dropFirst(removed)
        guard try ProjectFileWriteRecoveryStore.names(active.descriptor, maximum: 7, budget: budget)
            == Set(remaining.map { Data($0.0.utf8) }) else { throw ProjectFileWriteRecoveryStoreError.changed }
        for (name, object) in remaining {
            let leaf = Data(name.utf8)
            let actual: ProjectFileWriteRecoveryObject
            if name == ProjectFileWriteRecoveryRecordCodec.baselineLeaf || name == ProjectFileWriteRecoveryRecordCodec.proposalLeaf {
                actual = try ProjectFileWriteRecoveryStore.readPayloadObject(parent: active.descriptor, name: leaf,
                    maximum: 1_048_576, budget: budget)
            } else {
                actual = try ProjectFileWriteRecoveryStore.readObject(parent: active.descriptor, name: leaf,
                    maximum: name == ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf
                        ? ProjectFileWriteSourceContractCodec.maximumEncodedByteCount
                        : ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount, budget: budget)
            }
            guard actual == object else { throw ProjectFileWriteRecoveryStoreError.changed }
        }
    }

    fileprivate func validateCommitGraph(
        context: ProjectFileWriteArmedRecoveryContext,
        stageReady: ProjectFileWriteRecoveryObject
    ) throws {
        guard let active else { throw ProjectFileWriteRecoveryStoreError.invalidState }
        guard try ProjectFileWriteRecoveryStore.recoveryHierarchyIsCurrent(
            appRoot: appRoot, appIdentity: appIdentity,
            recoveryIdentity: context.anchorValue.slot.recoveryRootIdentity,
            profileIdentity: profileIdentity,
            lockIdentity: context.anchorValue.slot.lockIdentity,
            profileLeaf: ProjectFileWriteRecoveryStore.profileLeaf(profileID), budget: budget)
        else { throw ProjectFileWriteRecoveryStoreError.changed }
        guard ProjectFileWriteRecoveryIdentityContinuity.directory(
                context.anchorValue.slot.activeIdentity,
                try ProjectFileWriteRecoveryStore.identity(active.descriptor)),
              try ProjectFileWriteRecoveryStore.identity(
                parent: profile.descriptor, name: ProjectFileWriteRecoveryStore.activeLeaf)
                == ProjectFileWriteRecoveryStore.identity(active.descriptor),
              try ProjectFileWriteRecoveryStore.identity(
                parent: profile.descriptor, name: ProjectFileWriteRecoveryStore.lockLeaf)
                == context.anchorValue.slot.lockIdentity,
              try profileEvidenceIsCurrent() else {
            throw ProjectFileWriteRecoveryStoreError.changed
        }
            let baselineName = Data(ProjectFileWriteRecoveryRecordCodec.baselineLeaf.utf8)
            let proposalName = Data(ProjectFileWriteRecoveryRecordCodec.proposalLeaf.utf8)
            let sourceContractName = Data(
                ProjectFileWriteRecoveryRecordCodec.sourceContractLeaf.utf8)
            let anchorName = Data(ProjectFileWriteRecoveryRecordCodec.anchorLeaf.utf8)
            let stageReadyName = Data(
                ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf.utf8)
            let expectedNames = Set([
                baselineName, proposalName, sourceContractName,
                anchorName, stageReadyName,
            ])
            guard try ProjectFileWriteRecoveryStore.names(
                    active.descriptor, maximum: 7, budget: budget) == expectedNames,
                  try ProjectFileWriteRecoveryStore.readPayloadObject(
                    parent: active.descriptor, name: baselineName,
                    maximum: EditorTextLimits.maximumFileBytes,
                    budget: budget) == context.baseline,
                  try ProjectFileWriteRecoveryStore.readPayloadObject(
                    parent: active.descriptor, name: proposalName,
                    maximum: EditorTextLimits.maximumFileBytes,
                    budget: budget) == context.proposal,
                  try ProjectFileWriteRecoveryStore.readPayloadObject(
                    parent: active.descriptor, name: sourceContractName,
                    maximum: ProjectFileWriteSourceContractCodec.maximumEncodedByteCount,
                    budget: budget) == context.sourceContract,
                  try ProjectFileWriteRecoveryStore.readObject(
                    parent: active.descriptor, name: anchorName,
                    maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
                    budget: budget) == context.anchor,
                  try ProjectFileWriteRecoveryStore.readObject(
                    parent: active.descriptor, name: stageReadyName,
                    maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
                    budget: budget) == stageReady else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }

    }

    fileprivate func publishVerified(
        context: ProjectFileWriteArmedRecoveryContext,
        stageReady: ProjectFileWriteRecoveryObject,
        committed: ProjectFileWriteCommittedEndpointContext,
        finalProof: () throws -> Void
    ) throws -> ProjectFileWriteRecoveryObject {
        guard let active else {
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        try validateCommitGraph(context: context, stageReady: stageReady)

            let publication = ProjectFileWriteVerifiedPublicationInput(
                transaction: context.transaction,
                slot: context.anchorValue.slot,
                copies: context.copies,
                anchorLink: ProjectFileWriteRecoveryRecordLinkV1(
                    identity: context.anchor.identity,
                    leaf: ProjectFileWriteRecoveryRecordCodec.anchorLeaf,
                    sha256: ProjectFileWriteRecoveryStore.sha256(context.anchor.bytes)),
                namespaceReadyLink: ProjectFileWriteRecoveryRecordLinkV1(
                    identity: context.namespace.identity,
                    leaf: ProjectFileWriteRecoveryRecordCodec.namespaceReadyLeaf,
                    sha256: ProjectFileWriteRecoveryStore.sha256(context.namespace.bytes)),
                stageReadyLink: ProjectFileWriteRecoveryRecordLinkV1(
                    identity: stageReady.identity,
                    leaf: ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf,
                    sha256: ProjectFileWriteRecoveryStore.sha256(stageReady.bytes)),
                project: committed.project,
                committedIdentity: committed.committedIdentity,
                displacedIdentity: committed.displacedIdentity,
                sourceParentIdentity: committed.sourceParentIdentity,
                baselinePayload: context.copies.baseline.payload,
                proposalPayload: context.copies.proposal.payload,
                sourceContractPayload: context.copies.sourceContract.payload)
            let bytes = try ProjectFileWriteRecoveryRecordCodec
                .encodeSealedVerified(publication)
            try stageCheckpoint(.createVerified)
            try validateCommitGraph(context: context, stageReady: stageReady)
            try finalProof()
            let file = try RecoveryDescriptor.createExclusiveFile(
                parent: active.descriptor,
                name: Data(ProjectFileWriteRecoveryRecordCodec.verifiedLeaf.utf8),
                mode: 0o600,
                budget: budget)
            do {
                guard try performRecoveryMutation({
                    try ProjectFileWriteMutationScope.perform({ Darwin.fchmod(file.descriptor, 0o600) })
                }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
                try stageCheckpoint(.writeVerified)
                try bytes.withUnsafeBytes { raw in
                    var offset = 0
                    while offset < raw.count {
                        let count = try performRecoveryWrite {
                            try ProjectFileWriteMutationScope.perform { Darwin.write(
                                file.descriptor,
                                raw.baseAddress!.advanced(by: offset),
                                raw.count - offset) }
                        }
                        if count < 0, errno == EINTR { continue }
                        guard count > 0 else {
                            throw ProjectFileWriteRecoveryStore.failure()
                        }
                        offset += count
                    }
                }
                let identity = try ProjectFileWriteRecoveryStore.identity(file.descriptor)
                guard identity.kind == .regular, identity.linkCount == 1,
                      identity.owner == UInt64(geteuid()),
                      identity.permissions == 0o600, identity.flags == 0,
                      try ProjectFileWriteRecoveryStore.identity(
                        parent: active.descriptor,
                        name: Data(ProjectFileWriteRecoveryRecordCodec.verifiedLeaf.utf8))
                        == identity,
                      try ProjectFileWriteRecoveryStore.readExact(
                        file.descriptor,
                        maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount)
                        == bytes else {
                    throw ProjectFileWriteRecoveryStoreError.changed
                }
                try stageCheckpoint(.syncVerifiedFile)
                guard try performRecoveryMutation({ try ProjectFileWriteMutationScope.perform({ Darwin.fsync(file.descriptor) }) }) == 0,
                      try ProjectFileWriteRecoveryStore.identity(file.descriptor) == identity,
                      try ProjectFileWriteRecoveryStore.readExact(
                        file.descriptor,
                        maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount)
                        == bytes else {
                    throw ProjectFileWriteRecoveryStoreError.changed
                }
                file.close()
                try stageCheckpoint(.syncActiveAfterVerified)
                guard try performRecoveryMutation({ try ProjectFileWriteMutationScope.perform({ Darwin.fsync(active.descriptor) }) }) == 0
                else { throw ProjectFileWriteRecoveryStore.failure() }
                let object = ProjectFileWriteRecoveryObject(identity: identity, bytes: bytes)
                try stageCheckpoint(.verifiedReadback)
                guard try ProjectFileWriteRecoveryStore.readObject(
                        parent: active.descriptor,
                        name: Data(ProjectFileWriteRecoveryRecordCodec.verifiedLeaf.utf8),
                        maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
                        budget: budget) == object,
                      try ProjectFileWriteRecoveryRecordCodec.classifyGraph(
                        ProjectFileWriteRecoveryGraphObjects(
                            baseline: context.baseline,
                            proposal: context.proposal,
                            sourceContract: context.sourceContract,
                            anchor: context.anchor,
                            namespaceReady: context.namespace,
                            stageReady: stageReady,
                            verified: object)) == .verifiedNeedsCleanup else {
                    throw ProjectFileWriteRecoveryStoreError.changed
                }
                return object
        } catch {
            file.close()
            throw error
        }
    }

    private func publishStageReadyBytes(
        _ bytes: Data,
        active: RecoveryDescriptor
    ) throws -> ProjectFileWriteRecoveryObject {
        guard bytes.count <= ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount
        else { throw ProjectFileWriteRecoveryStoreError.unsupported }
        condition.lock()
        guard !closeRequested else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        let file: RecoveryDescriptor
        do {
            file = try RecoveryDescriptor.createExclusiveFile(
                parent: active.descriptor,
                name: Data(ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf.utf8),
                mode: 0o600,
                budget: budget)
            condition.unlock()
        } catch {
            condition.unlock()
            throw error
        }
        do {
            guard try performRecoveryMutation({
                try ProjectFileWriteMutationScope.perform({ Darwin.fchmod(file.descriptor, 0o600) })
            }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
            try stageCheckpoint(.writeStageReady)
            try bytes.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let count = try performRecoveryWrite {
                        try ProjectFileWriteMutationScope.perform { Darwin.write(
                            file.descriptor,
                            raw.baseAddress!.advanced(by: offset),
                            raw.count - offset) }
                    }
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else {
                        throw ProjectFileWriteRecoveryStore.failure()
                    }
                    offset += count
                }
            }
            let identity = try ProjectFileWriteRecoveryStore.identity(file.descriptor)
            guard identity.kind == .regular, identity.linkCount == 1,
                  identity.owner == UInt64(geteuid()),
                  identity.permissions == 0o600, identity.flags == 0,
                  try ProjectFileWriteRecoveryStore.identity(
                    parent: active.descriptor,
                    name: Data(ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf.utf8))
                    == identity,
                  try ProjectFileWriteRecoveryStore.readExact(
                    file.descriptor,
                    maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount)
                    == bytes else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            try stageCheckpoint(.syncStageReadyFile)
            guard try performRecoveryMutation({
                try ProjectFileWriteMutationScope.perform({ Darwin.fsync(file.descriptor) })
            }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
            guard try ProjectFileWriteRecoveryStore.identity(file.descriptor) == identity,
                  try ProjectFileWriteRecoveryStore.readExact(
                    file.descriptor,
                    maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount)
                    == bytes else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            file.close()
            try stageCheckpoint(.syncActiveAfterStageReady)
            guard try performRecoveryMutation({
                try ProjectFileWriteMutationScope.perform({ Darwin.fsync(active.descriptor) })
            }) == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
            let object = ProjectFileWriteRecoveryObject(
                identity: identity, bytes: bytes)
            guard try ProjectFileWriteRecoveryStore.readObject(
                parent: active.descriptor,
                name: Data(ProjectFileWriteRecoveryRecordCodec.stageReadyLeaf.utf8),
                maximum: ProjectFileWriteRecoveryRecordCodec.maximumRecordByteCount,
                budget: budget) == object else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            return object
        } catch {
            file.close()
            throw error
        }
    }

    private func performRecoveryMutation(_ body: () throws -> Int32) throws -> Int32 {
        condition.lock()
        guard !closeRequested, isCurrentThreadInLifecycle else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        defer { condition.unlock() }
        return try ProjectFileWriteMutationScope.perform(body)
    }

    private func performRecoveryWrite(_ body: () throws -> Int) throws -> Int {
        condition.lock()
        guard !closeRequested, isCurrentThreadInLifecycle else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        defer { condition.unlock() }
        return try ProjectFileWriteMutationScope.perform(body)
    }

    fileprivate func sealStageContinuation(
        with projectGrant: ProjectFileWriteRecoveryProjectGrant
    ) throws {
        // Frozen lock order is recovery session, then folder/service owner.
        // No user or test callback executes while either mutex is held.
        condition.lock()
        projectGrant.lockStageContinuationSeal()
        guard !closeRequested, !stageContinuationSealed,
              stagePreparationStarted, activeUses > 0, active != nil,
              isCurrentThreadInLifecycle,
              projectGrant.canSealStageContinuationLocked() else {
            projectGrant.unlockStageContinuationSeal()
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        stageContinuationSealed = true
        projectGrant.sealStageContinuationLocked()
        projectGrant.unlockStageContinuationSeal()
        condition.unlock()
        // T5 needs only the locked profile/active pair. Releasing these two
        // authenticated ancestors keeps recovery authority within the frozen
        // seven-descriptor allowance; cleanup never removes either ancestor.
        recovery.close()
        app.close()
    }

    private static func copy(
        _ object: ProjectFileWriteRecoveryObject, leaf: String
    ) -> ProjectFileWriteRecoveryCopyV1 {
        ProjectFileWriteRecoveryCopyV1(
            identity: object.identity, leaf: leaf,
            payload: ProjectFileWriteRecoveryPayloadLinkV1(
                byteCount: UInt64(object.bytes.count),
                sha256: ProjectFileWriteRecoveryStore.sha256(object.bytes)))
    }

    func close() { close(acceptingSealedContinuation: false) }

    fileprivate func closeSealedStageContinuation() {
        close(acceptingSealedContinuation: true)
    }

    private func close(acceptingSealedContinuation: Bool) {
        let reentrant = isCurrentThreadInLifecycle
        condition.lock()
        if cleanupComplete { condition.unlock(); return }
        if stageContinuationSealed, !acceptingSealedContinuation {
            condition.unlock()
            return
        }
        if acceptingSealedContinuation { stageContinuationSealed = false }
        closeRequested = true
        let shouldClean: Bool
        if activeUses == 0, !cleanupClaimed {
            cleanupClaimed = true
            shouldClean = true
        } else {
            shouldClean = false
        }
        if !shouldClean {
            if reentrant { condition.unlock(); return }
            while !cleanupComplete { condition.wait() }
            condition.unlock()
            return
        }
        condition.unlock()
        performCleanup()
    }

    private func finishUse() {
        markCurrentThreadLifecycle(entering: false)
        condition.lock()
        activeUses -= 1
        let shouldClean = closeRequested && activeUses == 0 && !cleanupClaimed
        if shouldClean { cleanupClaimed = true }
        condition.broadcast()
        condition.unlock()
        if shouldClean { performCleanup() }
    }

    private func performCleanup() {
        markCurrentThreadLifecycle(entering: true)
        _ = flock(lockDescriptor.descriptor, LOCK_UN)
        active?.close(); active = nil
        lockDescriptor.close(); profile.close(); recovery.close(); app.close()
        processGate.release()
        markCurrentThreadLifecycle(entering: false)
        condition.lock()
        cleanupComplete = true
        condition.broadcast()
        condition.unlock()
    }

    private var isCurrentThreadInLifecycle: Bool {
        (Thread.current.threadDictionary[lifecycleThreadKey] as? Int ?? 0) > 0
    }

    private func markCurrentThreadLifecycle(entering: Bool) {
        let values = Thread.current.threadDictionary
        let count = values[lifecycleThreadKey] as? Int ?? 0
        if entering { values[lifecycleThreadKey] = count + 1 }
        else if count > 1 { values[lifecycleThreadKey] = count - 1 }
        else { values.removeObject(forKey: lifecycleThreadKey) }
    }

    var description: String { "ProjectFileWriteRecoverySession([redacted])" }
    var debugDescription: String { description }
    deinit { close() }
}

fileprivate final class ProjectFileWriteRecoveryArmedOwner: @unchecked Sendable {
    private enum State: Equatable {
        case armed, preparing, transferred, committing
        case verified, uncertain, failed, closing, closed
    }

    private struct Resources {
        let session: ProjectFileWriteRecoverySession
        let projectGrant: ProjectFileWriteRecoveryProjectGrant
    }

    private let condition = NSCondition()
    private let preparationThreadKey =
        "Fusion.ProjectFileWriteRecoveryArmedOwner.\(UUID().uuidString)"
    private var state: State = .armed
    private var armedCloseRequested = false
    private var session: ProjectFileWriteRecoverySession?
    private var projectGrant: ProjectFileWriteRecoveryProjectGrant?
    private var context: ProjectFileWriteArmedRecoveryContext?
    private var prepared: ProjectFileWritePreparedStageContext?
    private var stageReady: ProjectFileWriteRecoveryObject?

    init(
        session: ProjectFileWriteRecoverySession,
        projectGrant: ProjectFileWriteRecoveryProjectGrant,
        context: ProjectFileWriteArmedRecoveryContext
    ) {
        self.session = session; self.projectGrant = projectGrant
        self.context = context
    }

    func prepareAndTransfer() throws -> ProjectFileWritePreparedAttempt {
        condition.lock()
        guard state == .armed, let session, let projectGrant, let context else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        state = .preparing
        condition.unlock()
        markCurrentThreadPreparing(true)
        var sealedPrepared: ProjectFileWritePreparedStageContext?
        var sealedStageReady: ProjectFileWriteRecoveryObject?

        do {
            try projectGrant.withStagePreparation {
                try session.withStagePreparation {
                    let prepared = try projectGrant.materializeStage(
                        context: context,
                        worker: session.stageWorker,
                        checkpoint: session.stageCheckpoint)
                    try session.stageCheckpoint(.createStageReady)
                    try projectGrant.validatePreparedPublication(
                        context: context,
                        prepared: prepared,
                        worker: session.stageWorker,
                        checkpoint: session.stageCheckpoint)
                    let published = try session.publishStageReady(
                        context: context, prepared: prepared)
                    try session.stageCheckpoint(.precommitRevalidation)
                    try projectGrant.validatePrecommit(
                        context: context,
                        prepared: prepared,
                        worker: session.stageWorker,
                        checkpoint: session.stageCheckpoint)
                    try session.sealStageContinuation(with: projectGrant)
                    sealedPrepared = prepared
                    sealedStageReady = published
                }
            }
            try session.stageCheckpoint(.preparedBeforeTransfer)
        } catch {
            markCurrentThreadPreparing(false)
            condition.lock()
            let resources: Resources?
            if state == .preparing, armedCloseRequested {
                state = .closing
                resources = takeResourcesLocked()
            } else {
                if state == .preparing { state = .failed }
                resources = nil
            }
            condition.broadcast()
            condition.unlock()
            if let resources {
                close(resources)
                finishClose()
            }
            throw error
        }
        markCurrentThreadPreparing(false)

        condition.lock()
        let resources: Resources?
        if state == .preparing, armedCloseRequested {
            state = .closing
            resources = takeResourcesLocked()
        } else if state == .preparing,
                  let sealedPrepared, let sealedStageReady {
            self.prepared = sealedPrepared
            self.stageReady = sealedStageReady
            state = .transferred
            resources = nil
        } else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        condition.broadcast()
        condition.unlock()
        if let resources {
            close(resources)
            finishClose()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        return ProjectFileWritePreparedAttempt(owner: self)
    }

    func commit(
        preparedAttempt: ProjectFileWritePreparedAttempt,
        permit: ProjectFileWriteCommitPermit?,
        source: ProjectFileWriteSourceObservation,
        baseline: UnsafeRawBufferPointer,
        proposed: UnsafeRawBufferPointer
    ) throws -> ProjectFileWriteVerifiedCleanupProof {
        guard let permit else { throw ProjectFileWriteRecoveryStoreError.invalidState }
        condition.lock()
        guard state == .transferred,
              let session, let projectGrant, let context,
              let prepared, let stageReady else {
            condition.unlock()
            throw ProjectFileWriteRecoveryStoreError.invalidState
        }
        state = .committing
        condition.unlock()

        var proof: ProjectFileWriteVerifiedCleanupProof?
        do {
            guard try Self.matches(
                    source: source, context: context,
                    baseline: baseline, proposed: proposed) else {
                throw ProjectFileWriteRecoveryStoreError.changed
            }
            try session.withPreparedCommit {
                let committed = try projectGrant.commitPreparedStage(
                    context: context,
                    prepared: prepared,
                    preparedAttempt: preparedAttempt,
                    admission: { _, exchange in
                        try permit.admit(expecting: context.input.attemptKey, exchange)
                    },
                    worker: session.stageWorker,
                    exchanger: session.exchanger,
                    validateRecoveryGraph: {
                        try permit.validateRoot()
                        try session.validateCommitGraph(context: context, stageReady: stageReady)
                    },
                    checkpoint: session.stageCheckpoint)
                let verified = try session.publishVerified(
                    context: context,
                    stageReady: stageReady,
                    committed: committed,
                    finalProof: {
                        try permit.validateRoot()
                        try projectGrant.proveCommitEndpoints(context: context, prepared: prepared,
                            exchanged: true, worker: session.stageWorker)
                    })
                try session.finalizeVerified(context: context, prepared: prepared,
                    stageReady: stageReady, verified: verified,
                    projectGrant: projectGrant, permit: permit)
                proof = ProjectFileWriteVerifiedCleanupProof(context: context, committed: committed)
            }
        } catch {
            condition.lock()
            if state == .committing { state = .uncertain }
            condition.broadcast()
            condition.unlock()
            throw error
        }
        condition.lock()
        if state == .committing { state = .verified }
        condition.broadcast()
        condition.unlock()
        guard let proof else { throw ProjectFileWriteRecoveryStoreError.invalidState }
        return proof
    }

    private static func matches(
        source: ProjectFileWriteSourceObservation,
        context: ProjectFileWriteArmedRecoveryContext,
        baseline: UnsafeRawBufferPointer,
        proposed: UnsafeRawBufferPointer
    ) throws -> Bool {
        let baselineMatches = context.input.baseline.withUnsafeBytes {
            $0.elementsEqual(baseline)
        }
        let proposalMatches = context.input.proposal.withUnsafeBytes {
            $0.elementsEqual(proposed)
        }
        guard baselineMatches, proposalMatches,
              source.byteCount == baseline.count else { return false }
        var value = Darwin.stat()
        value.st_dev = dev_t(truncatingIfNeeded: context.input.sourceIdentity.device)
        value.st_ino = ino_t(context.input.sourceIdentity.inode)
        value.st_gen = UInt32(truncatingIfNeeded: context.input.sourceIdentity.generation)
        value.st_mode = mode_t(S_IFREG)
        let expectedDescriptor = try ProjectDescriptorIdentity(metadata: value)
        guard source.identity == expectedDescriptor,
              source.metadata.mode == context.contract.metadata.mode,
              source.metadata.owner == context.contract.metadata.owner,
              source.metadata.group == context.contract.metadata.group,
              source.metadata.flags == context.contract.metadata.flags else {
            return false
        }
        let acl: ProjectFileWriteSourceContractACL
        switch source.metadata.acl {
        case .absent:
            acl = .absent
        case .present(_, let entries, let globalFlags):
            acl = .present(entries: entries, globalFlags: globalFlags)
        }
        let xattrs = source.metadata.xattrs.map {
            ProjectFileWriteSourceContractXattr(name: $0.key, value: $0.value)
        }.sorted { $0.name.lexicographicallyPrecedes($1.name) }
        return acl == context.contract.metadata.acl
            && xattrs == context.contract.metadata.reproducibleXattrs
    }

    func closeArmed() {
        let reentrant = isCurrentThreadPreparing
        condition.lock()
        while true {
            switch state {
            case .armed, .failed:
                state = .closing
                let resources = takeResourcesLocked()
                condition.broadcast()
                condition.unlock()
                if let resources { close(resources) }
                finishClose()
                return
            case .preparing:
                armedCloseRequested = true
                condition.broadcast()
                if reentrant { condition.unlock(); return }
                while state == .preparing || state == .closing {
                    condition.wait()
                }
            case .transferred, .committing, .verified, .uncertain, .closed:
                condition.unlock()
                return
            case .closing:
                if reentrant { condition.unlock(); return }
                while state == .closing { condition.wait() }
            }
        }
    }

    func closePrepared() {
        condition.lock()
        while true {
            switch state {
            case .transferred, .verified, .uncertain, .failed, .armed:
                state = .closing
                let resources = takeResourcesLocked()
                condition.broadcast()
                condition.unlock()
                if let resources { close(resources) }
                finishClose()
                return
            case .preparing, .committing, .closing:
                condition.wait()
            case .closed:
                condition.unlock()
                return
            }
        }
    }

    private func takeResourcesLocked() -> Resources? {
        guard let session, let projectGrant else { return nil }
        self.session = nil
        self.projectGrant = nil
        context = nil
        prepared = nil
        stageReady = nil
        return Resources(session: session, projectGrant: projectGrant)
    }

    private func close(_ resources: Resources) {
        resources.projectGrant.closeSealedStageContinuation()
        resources.session.closeSealedStageContinuation()
    }

    private func finishClose() {
        condition.lock()
        state = .closed
        condition.broadcast()
        condition.unlock()
    }

    private var isCurrentThreadPreparing: Bool {
        Thread.current.threadDictionary[preparationThreadKey] as? Bool == true
    }

    private func markCurrentThreadPreparing(_ value: Bool) {
        if value { Thread.current.threadDictionary[preparationThreadKey] = true }
        else { Thread.current.threadDictionary.removeObject(forKey: preparationThreadKey) }
    }
}

private enum RecoveryProcessGate {
    struct Key: Hashable {
        let appDevice: UInt64
        let appInode: UInt64
        let profileID: UUID
    }

    final class Token: @unchecked Sendable {
        private let key: Key
        private let lock = NSLock()
        private var released = false
        fileprivate init(key: Key) { self.key = key }
        func release() {
            lock.lock()
            guard !released else { lock.unlock(); return }
            released = true; lock.unlock()
            RecoveryProcessGate.release(key)
        }
        deinit { release() }
    }

    private static let lock = NSLock()
    private static var held = Set<Key>()

    static func acquire(_ key: Key) -> Token? {
        lock.lock(); defer { lock.unlock() }
        guard held.insert(key).inserted else { return nil }
        return Token(key: key)
    }

    private static func release(_ key: Key) {
        lock.lock(); held.remove(key); lock.unlock()
    }
}

private final class RecoveryDescriptor: @unchecked Sendable {
    let descriptor: Int32
    private let reservation: ProjectResourceBudget.Reservation?
    private let ownsDescriptor: Bool
    private let lock = NSLock()
    private var closed = false

    static func open(url: URL, budget: ProjectResourceBudget) throws
        -> RecoveryDescriptor {
        try create(budget: budget) {
            try url.withUnsafeFileSystemRepresentation { pointer in
                guard let pointer else { throw ProjectFileWriteRecoveryStoreError.system }
                let value = Darwin.open(
                    pointer, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard value >= 0 else { throw ProjectFileWriteRecoveryStore.failure() }
                return value
            }
        }
    }

    static func borrowed(_ descriptor: Int32) -> RecoveryDescriptor {
        RecoveryDescriptor(
            descriptor: descriptor, reservation: nil, ownsDescriptor: false)
    }

    static func openDirectory(parent: Int32, name: Data,
                              budget: ProjectResourceBudget) throws
        -> RecoveryDescriptor {
        try create(budget: budget) {
            let value = try ProjectFileWriteRecoveryStore.withName(name) {
                Darwin.openat(parent, $0,
                              O_RDONLY | O_DIRECTORY | O_NONBLOCK
                                | O_NOFOLLOW | O_CLOEXEC)
            }
            guard value >= 0 else { throw ProjectFileWriteRecoveryStore.failure() }
            return value
        }
    }

    static func duplicateDirectory(_ descriptor: Int32,
                                   budget: ProjectResourceBudget) throws
        -> RecoveryDescriptor {
        try create(budget: budget) {
            let value = Darwin.fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
            guard value >= 0 else { throw ProjectFileWriteRecoveryStore.failure() }
            return value
        }
    }

    static func openRegularFile(parent: Int32, name: Data,
                                budget: ProjectResourceBudget) throws
        -> RecoveryDescriptor {
        try create(budget: budget) {
            let value = try ProjectFileWriteRecoveryStore.withName(name) {
                Darwin.openat(parent, $0,
                              O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            }
            guard value >= 0 else { throw ProjectFileWriteRecoveryStore.failure() }
            return value
        }
    }

    static func openOptionalDirectory(parent: Int32, name: Data,
                                      budget: ProjectResourceBudget) throws
        -> RecoveryDescriptor? {
        let reservation: ProjectResourceBudget.Reservation
        do { reservation = try budget.reserve([.init(.fileDescriptor)]) }
        catch { throw ProjectFileWriteRecoveryStoreError.descriptorLimit }
        let value = try ProjectFileWriteRecoveryStore.withName(name) {
            Darwin.openat(parent, $0,
                          O_RDONLY | O_DIRECTORY | O_NONBLOCK
                            | O_NOFOLLOW | O_CLOEXEC)
        }
        guard value >= 0 else {
            let saved = errno
            reservation.release()
            if saved == ENOENT { return nil }
            if saved == ENOTDIR || saved == ELOOP {
                throw ProjectFileWriteRecoveryStoreError.wrongType
            }
            errno = saved
            throw ProjectFileWriteRecoveryStore.failure()
        }
        return RecoveryDescriptor(
            descriptor: value, reservation: reservation, ownsDescriptor: true)
    }

    static func openLock(parent: Int32, name: Data,
                         budget: ProjectResourceBudget) throws -> RecoveryDescriptor {
        try create(budget: budget) {
            let value = try ProjectFileWriteRecoveryStore.withName(name) {
                Darwin.openat(parent, $0,
                              O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            }
            guard value >= 0 else { throw ProjectFileWriteRecoveryStore.failure() }
            return value
        }
    }

    static func openOptionalLock(parent: Int32, name: Data,
                                 budget: ProjectResourceBudget) throws
        -> RecoveryDescriptor? {
        let reservation: ProjectResourceBudget.Reservation
        do { reservation = try budget.reserve([.init(.fileDescriptor)]) }
        catch { throw ProjectFileWriteRecoveryStoreError.descriptorLimit }
        let value = try ProjectFileWriteRecoveryStore.withName(name) {
            Darwin.openat(parent, $0,
                          O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        guard value >= 0 else {
            let saved = errno
            reservation.release()
            if saved == ENOENT { return nil }
            errno = saved
            throw ProjectFileWriteRecoveryStore.failure()
        }
        return RecoveryDescriptor(
            descriptor: value, reservation: reservation, ownsDescriptor: true)
    }

    static func createExclusiveFile(parent: Int32, name: Data, mode: mode_t,
                                    budget: ProjectResourceBudget) throws
        -> RecoveryDescriptor {
        try create(budget: budget) {
            let value = try ProjectFileWriteRecoveryStore.withName(name) { pointer in
                try ProjectFileWriteMutationScope.perform { Darwin.openat(parent, pointer,
                              O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                              mode) }
            }
            guard value >= 0 else {
                if errno == EEXIST { throw ProjectFileWriteRecoveryStoreError.retained }
                throw ProjectFileWriteRecoveryStore.failure()
            }
            return value
        }
    }

    private static func create(budget: ProjectResourceBudget,
                               _ body: () throws -> Int32) throws
        -> RecoveryDescriptor {
        let reservation: ProjectResourceBudget.Reservation
        do { reservation = try budget.reserve([.init(.fileDescriptor)]) }
        catch { throw ProjectFileWriteRecoveryStoreError.descriptorLimit }
        do {
            return RecoveryDescriptor(
                descriptor: try body(), reservation: reservation,
                ownsDescriptor: true)
        }
        catch { reservation.release(); throw error }
    }

    private init(descriptor: Int32,
                 reservation: ProjectResourceBudget.Reservation?,
                 ownsDescriptor: Bool) {
        self.descriptor = descriptor
        self.reservation = reservation
        self.ownsDescriptor = ownsDescriptor
    }

    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true; lock.unlock()
        if ownsDescriptor { _ = Darwin.close(descriptor) }
        reservation?.release()
    }

    deinit { close() }
}
