import Foundation
import FusionCore

struct ProjectSelectionContext: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let requestID: UUID
    let windowID: UUID
    let profileID: LocalProfileID
    let grantID: ProjectGrantID
    let grantRevision: UInt64
    let rootIdentity: ProjectFileIdentity
    let displayName: String
    let persistence: ProjectGrantPersistence
    let allowsAgentReading: Bool
    let allowsWorkingAgentAccess: Bool
    /// Service-owned lifetime used by agent leases in all windows on this root.
    let agentLiveness: ProjectFileWriteLivenessLeaf?
    /// Presentation only, captured from the already-open root. Never an authority
    /// or a current-location lookup; excluded from the exact selection identity.
    var capturedRootDisplayPath: String? = nil

    init(requestID: UUID, windowID: UUID, profileID: LocalProfileID, grantID: ProjectGrantID,
         grantRevision: UInt64, rootIdentity: ProjectFileIdentity, displayName: String,
         persistence: ProjectGrantPersistence, allowsAgentReading: Bool = false, allowsWorkingAgentAccess: Bool = true,
         capturedRootDisplayPath: String? = nil, agentLiveness: ProjectFileWriteLivenessLeaf? = nil) {
        self.requestID = requestID; self.windowID = windowID; self.profileID = profileID
        self.grantID = grantID; self.grantRevision = grantRevision; self.rootIdentity = rootIdentity
        self.displayName = displayName; self.persistence = persistence
        self.allowsAgentReading = allowsAgentReading
        self.allowsWorkingAgentAccess = allowsWorkingAgentAccess
        self.capturedRootDisplayPath = capturedRootDisplayPath
        self.agentLiveness = agentLiveness
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.requestID == rhs.requestID && lhs.windowID == rhs.windowID &&
        lhs.profileID == rhs.profileID && lhs.grantID == rhs.grantID &&
        lhs.grantRevision == rhs.grantRevision && lhs.rootIdentity == rhs.rootIdentity &&
        lhs.displayName == rhs.displayName && lhs.persistence == rhs.persistence &&
        lhs.allowsAgentReading == rhs.allowsAgentReading && lhs.allowsWorkingAgentAccess == rhs.allowsWorkingAgentAccess
    }
    var description: String { "ProjectSelectionContext([redacted])" }
    var debugDescription: String { description }

    var agentAccessIsCurrent: Bool {
        guard let agentLiveness else { return true }
        return (try? agentLiveness.validate()) != nil
    }

    func capturedDisplayPath(for relativePath: ProjectRelativePath) -> String? {
        guard let root = capturedRootDisplayPath else { return nil }
        let suffix = relativePath.components.map(ProjectDisplayPath.component).joined(separator: "/")
        return root + (root.hasSuffix("/") || suffix.isEmpty ? "" : "/") + suffix
    }
}

enum ProjectAccessError: String, Error, Sendable {
    case selectionInProgress, staleSelection, grantUnavailable, metadataConflict, cleanupFailed, writeUpgradeRequired
}

/// Issued only from a live, acknowledged read/write bookmark. The service
/// invalidates its shared lifetime before releasing or forgetting the root.
struct RememberedAgentProject: Sendable {
    let url: URL
    let projectKey: String
    let binding: String
    let liveness: ProjectFileWriteLivenessLeaf

    fileprivate init(url: URL, projectKey: String, record: ProjectGrantRecord,
                     identity: ProjectBookmarkRootIdentity, liveness: ProjectFileWriteLivenessLeaf) {
        self.url = url
        self.projectKey = projectKey
        binding = "\(record.id.rawValue.uuidString):\(record.revision):\(identity.volumeID.uuidString):\(identity.fileID):\(projectKey)"
        self.liveness = liveness
    }

    var isCurrent: Bool { (try? liveness.validate()) != nil }
}

enum ProjectAccessCheckpoint: Sendable { case cancellationEntered(UUID), profileRecoveryWaiting(UUID) }

/// Sealed live-service identity. It is intentionally separate from the inert
/// public-facing access key and cannot retain or recreate OS authority.
struct ProjectFileWriteAccessLiveToken: Sendable {
    let accessID: UUID
    let profileEpoch: UUID
    let rootEpoch: UUID
    let context: ProjectFileWriteConsentContext
    let serviceLiveness: ProjectFileWriteLivenessLeaf

    fileprivate init(accessID: UUID, profileEpoch: UUID, rootEpoch: UUID,
                     context: ProjectFileWriteConsentContext,
                     serviceLiveness: ProjectFileWriteLivenessLeaf) {
        self.accessID = accessID; self.profileEpoch = profileEpoch
        self.rootEpoch = rootEpoch; self.context = context
        self.serviceLiveness = serviceLiveness
    }
}

/// Only this service can seal an approved live read/write project root into an
/// index admission. The root may be restored from a remembered write approval;
/// read-only roots, inert metadata and agent grants cannot mint this permit.
struct ProjectRepositoryIndexAccessPermit: Sendable, CustomStringConvertible {
    let id: UUID
    let selection: ProjectSelectionContext
    let intent: NativeGitIndexMutationIntent
    let originalPickerURL: URL
    let linkedPrimaryURL: URL?
    fileprivate init(id: UUID, authorization: ProjectRepositoryIndexAuthorization, originalPickerURL: URL) {
        self.id = id; selection = authorization.selection; intent = authorization.intent
        self.originalPickerURL = originalPickerURL
        linkedPrimaryURL = authorization.linkedPrimaryURL
    }
    var description: String { "ProjectRepositoryIndexAccessPermit([redacted])" }
}

private struct ProjectFileWriteServiceLivenessEntry {
    let context: ProjectFileWriteConsentContext
    let profileEpoch: UUID
    let rootEpoch: UUID
    let leaf: ProjectFileWriteLivenessLeaf
}

private struct ProjectAgentReadPromotion {
    let id: UUID
    /// The exact durable authority whose explicit consent this operation is
    /// promoting. Forget Access uses this record while publication is still
    /// in flight, before the candidate has become a visible stored root.
    let prior: ProjectGrantRecord
}

protocol ProjectFileWriteAccessRetaining: AnyObject, Sendable {}

/// Device-owned project authority. Chat selection may restore an approved
/// bookmark, but chat metadata never supplies a URL or grants access itself.
actor ProjectAccessService {
    nonisolated let fileWriteServiceID = UUID()
    private let storage: any ProjectGrantStoring
    private let bookmarks: any SecurityScopedBookmarking
    private let opener: any ProjectSelectedRootOpening
    private let budget: ProjectResourceBudget
    private let writeAccessFileSystem: any ProjectFileWriteAccessFileSystem
    private let writeSecurityScoping: any ProjectFileWriteSecurityScoping
    private let indexSecurityScoping: any ProjectRepositoryIndexSecurityScoping
    private let indexFileSystem: any ProjectContentFileSystem
    private let fileWriteSelectionCleanupCheckpoint: @Sendable (UUID) async -> Void
    private let fileWriteLivenessFactory: @Sendable () -> ProjectFileWriteLivenessLeaf
    private let now: @Sendable () -> Date
    private let checkpoint: @Sendable (ProjectAccessCheckpoint) -> Void
    private let profileID: LocalProfileID
    private var roots: [ProjectGrantID: Root] = [:]
    private var grantRevocations: [ProjectGrantID: UUID] = [:]
    private var forgettingGrants: Set<ProjectGrantID> = []
    private var windows: [UUID: ProjectSelectionContext] = [:]
    private var pending: [UUID: Pending] = [:]
    private var windowPending: [UUID: UUID] = [:]
    private var windowEpochs: [UUID: UUID] = [:]
    private var recovery: Recovery?
    private var isReloading: Bool { recovery != nil }
    private var profileEpoch = UUID()
    private var metadataOperations: Set<UUID> = []
    /// One durable agent-read promotion may own a project identity at a time.
    /// Reserve synchronously before the first await so two windows cannot both
    /// observe missing consent and create duplicate remembered grants.
    private var agentReadPromotions: [ProjectFileIdentity: ProjectAgentReadPromotion] = [:]
    private var fileWriteSelectionClaims: Set<UUID> = []
    private var fileWriteSelections: [UUID: ProjectFileWriteSelectionStorage] = [:]
    private var fileWriteOperations: Set<UUID> = []
    private var fileWriteLiveness: [UUID: ProjectFileWriteServiceLivenessEntry] = [:]
    private var retainedFileWriteAccesses: [UUID: any ProjectFileWriteAccessRetaining] = [:]
    private var indexAdmissions: [UUID: RepositoryIndexAdmission] = [:]
    private var quiescenceWaiters: [CheckedContinuation<Void, Never>] = []

    init(storage: any ProjectGrantStoring, bookmarks: any SecurityScopedBookmarking = SecurityScopedBookmarks(),
         opener: any ProjectSelectedRootOpening = ProjectSelectedRootOpener(), budget: ProjectResourceBudget,
         writeAccessFileSystem: any ProjectFileWriteAccessFileSystem = ProjectFileWriteAccessPOSIXFileSystem(),
         writeSecurityScoping: any ProjectFileWriteSecurityScoping = ProjectFileWriteURLSecurityScoping(),
         indexSecurityScoping: any ProjectRepositoryIndexSecurityScoping = ProjectRepositoryIndexURLSecurityScoping(),
         indexFileSystem: any ProjectContentFileSystem = ProjectContentPOSIXFileSystem(),
         fileWriteSelectionCleanupCheckpoint: @escaping @Sendable (UUID) async -> Void = { _ in },
         fileWriteLivenessFactory: @escaping @Sendable () -> ProjectFileWriteLivenessLeaf = {
             ProjectFileWriteLivenessLeaf()
         },
         profileID: LocalProfileID, now: @escaping @Sendable () -> Date = { Date() },
         checkpoint: @escaping @Sendable (ProjectAccessCheckpoint) -> Void = { _ in }) {
        self.storage = storage; self.bookmarks = bookmarks; self.opener = opener; self.budget = budget
        self.writeAccessFileSystem = writeAccessFileSystem
        self.writeSecurityScoping = writeSecurityScoping
        self.indexSecurityScoping = indexSecurityScoping; self.indexFileSystem = indexFileSystem
        self.fileWriteSelectionCleanupCheckpoint = fileWriteSelectionCleanupCheckpoint
        self.fileWriteLivenessFactory = fileWriteLivenessFactory
        self.profileID = profileID; self.now = now; self.checkpoint = checkpoint
    }

    func loadProfile() async throws -> LocalProfileID {
        let operation = try beginMetadataOperation()
        let epoch = profileEpoch
        defer { endMetadataOperation(operation) }
        if let document = try await storage.load() {
            try checkProfileEpoch(epoch)
            if document.profileID != profileID { throw ProjectError.profileConflict }
        }
        try checkProfileEpoch(epoch)
        return profileID
    }

    func rememberedGrants() async throws -> [ProjectGrantRecord] {
        let operation = try beginMetadataOperation()
        let epoch = profileEpoch
        defer { endMetadataOperation(operation) }
        let loaded = try await storage.load()
        try checkProfileEpoch(epoch)
        guard let document = loaded else { return [] }
        guard document.profileID == profileID else { throw ProjectError.profileConflict }
        // Records expose needsReselection; loading never resolves or starts scopes.
        return document.grants
    }

    /// An approval whose folder can no longer be found cannot be matched. It stays
    /// listed in Folder access, where the user can forget it.
    func rememberedGrants(for project: NativeChatProjectReference) async throws -> [ProjectGrantRecord] {
        try await rememberedGrants().filter { record in
            guard let url = try? bookmarks.resolve(record.bookmark).url else { return false }
            return NativeChatProjectReference.forFolder(url, displayName: record.displayName)?.key == project.key
        }
    }

    func selectedGrant(windowID: UUID) -> ProjectSelectionContext? { windows[windowID] }

    func prepareSelection(pickerURL: URL, windowID: UUID, requestID: UUID,
                          persistence: ProjectGrantPersistence = .sessionOnly) async throws -> ProjectSelectionContext {
        guard !isReloading, windowPending[windowID] == nil, pending[requestID] == nil else { throw ProjectAccessError.selectionInProgress }
        let transaction = Pending(windowID: windowID)
        pending[requestID] = transaction; windowPending[windowID] = requestID
        do {
            try Task.checkCancellation()
            let scope = try budget.reserve([.init(.rootScope)])
            guard bookmarks.start(pickerURL) else { scope.release(); throw ProjectError.permissionLost }
            let opened: ProjectOpenedRoot
            do { opened = try opener.open(pickerURL, budget: budget) }
            catch { bookmarks.stop(pickerURL); scope.release(); throw error }
            let grantID = ProjectGrantID()
            let displayName: String
            do {
                displayName = try ProjectRawName(bytes: Data(pickerURL.lastPathComponent.utf8)).displayName
            } catch { opened.close(); bookmarks.stop(pickerURL); scope.release(); throw error }
            let root = Root(id: grantID, profileID: profileID, url: pickerURL, opened: opened,
                            scope: scope, bookmarks: bookmarks, displayName: displayName, candidate: requestID,
                            allowsAgentReading: persistence.remembersAgentReading)
            roots[grantID] = root; transaction.grantID = grantID
            if persistence.isRemembered {
                let date = now()
                let record = try ProjectGrantRecord(id: grantID, ownerID: profileID, revision: 1, mode: .readWrite,
                    bookmark: bookmarks.createProjectBookmark(pickerURL, opened: opened), displayName: displayName,
                    allowsAgentReading: persistence.remembersAgentReading, createdAt: date, updatedAt: date)
                // Retain the exact intended record even if rename succeeded but fsync failed.
                transaction.intendedRecord = record
                do {
                    guard try await storage.replace(record, expecting: nil) else { throw ProjectAccessError.metadataConflict }
                    transaction.commitMayHaveSucceeded = true
                } catch ProjectGrantStorageError.commitUncertain {
                    transaction.commitMayHaveSucceeded = true
                    throw ProjectGrantStorageError.commitUncertain
                }
                root.record = record
            }
            try check(transaction, requestID: requestID)
            try await validate(root)
            try check(transaction, requestID: requestID)
            transaction.ready = true
            return context(root, windowID: windowID, requestID: requestID)
        } catch {
            do { try await discard(requestID: requestID, transaction: transaction) }
            catch { throw ProjectAccessError.cleanupFailed }
            throw error
        }
    }

    /// A chat-selection gesture can reuse device-owned consent. The chat's hash
    /// only selects among approved roots; it never supplies a filesystem URL.
    func prepareRememberedSelection(project: NativeChatProjectReference, grantID: ProjectGrantID? = nil, windowID: UUID,
                                   requestID: UUID) async throws -> ProjectSelectionContext {
        guard !isReloading, windowPending[windowID] == nil, pending[requestID] == nil else {
            throw ProjectAccessError.selectionInProgress
        }
        let transaction = Pending(windowID: windowID)
        let epoch = profileEpoch, revocations = grantRevocations
        pending[requestID] = transaction; windowPending[windowID] = requestID
        do {
            try check(transaction, requestID: requestID)
            var matchingRoot = roots.values.filter {
                (grantID == nil || $0.id == grantID) && isShareable($0) && !$0.windows.isEmpty &&
                !forgettingGrants.contains($0.id) &&
                NativeChatProjectReference.forFolder($0.url, displayName: $0.displayName)?.key == project.key
            }.sorted {
                if $0.allowsSourceWrites != $1.allowsSourceWrites { return $0.allowsSourceWrites }
                if $0.allowsAgentReading != $1.allowsAgentReading { return $0.allowsAgentReading }
                if $0.id == $1.id { return false }
                if $0.id == windows[windowID]?.grantID { return true }
                if $1.id == windows[windowID]?.grantID { return false }
                return $0.id.rawValue.uuidString < $1.id.rawValue.uuidString
            }.first
            if matchingRoot?.allowsSourceWrites != true || matchingRoot?.allowsAgentReading != true {
                let records = try await rememberedGrants().sorted {
                    if $0.mode != $1.mode { return $0.mode == .readWrite }
                    if $0.allowsAgentReading != $1.allowsAgentReading { return $0.allowsAgentReading }
                    if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                    return $0.id.rawValue.uuidString < $1.id.rawValue.uuidString
                }
                try checkProfileEpoch(epoch)
                try check(transaction, requestID: requestID)
                var matched: (ProjectGrantRecord, ProjectBookmarkResolution)?
                let requested = records.first { $0.id == grantID }
                for record in records {
                    // Explicit agent-read promotion retains the original bookmark in a sibling grant.
                    if grantID != nil {
                        guard let requested, sameSavedProjectAuthority(record, requested) else { continue }
                    }
                    if matchingRoot != nil && record.mode != .readWrite { continue }
                    guard !forgettingGrants.contains(record.id),
                          revocations[record.id] == grantRevocations[record.id] else { continue }
                    guard let resolution = try? bookmarks.resolve(record.bookmark),
                          NativeChatProjectReference.forFolder(resolution.url, displayName: record.displayName)?.key == project.key else { continue }
                    guard !resolution.isStale else { throw ProjectError.rootContinuityUnproven }
                    matched = (record, resolution); break
                }
                if let (record, resolution) = matched {
                    let url = resolution.url
                    if let existing = roots[record.id] {
                        guard isShareable(existing), existing.record == record else {
                            throw ProjectAccessError.selectionInProgress
                        }
                        matchingRoot = existing
                    } else {
                        if grantID != nil && resolution.rootIdentity == nil {
                            throw ProjectError.rootContinuityUnproven
                        }
                        let scope = try budget.reserve([.init(.rootScope)])
                        guard bookmarks.start(url) else { scope.release(); throw ProjectError.permissionLost }
                        let opened: ProjectOpenedRoot
                        do { opened = try opener.open(url, budget: budget) }
                        catch { bookmarks.stop(url); scope.release(); throw error }
                        do { try resolution.rootIdentity?.validate(opened) }
                        catch { opened.close(); bookmarks.stop(url); scope.release(); throw error }
                        let root = Root(id: record.id, profileID: profileID, url: url, opened: opened,
                            scope: scope, bookmarks: bookmarks, displayName: record.displayName,
                            candidate: requestID, allowsSourceWrites: record.mode == .readWrite,
                            allowsAgentReading: record.allowsAgentReading,
                            hasVerifiedBookmarkIdentity: resolution.rootIdentity != nil)
                        root.record = record
                        roots[record.id] = root
                        matchingRoot = root
                    }
                }
            }
            guard let root = matchingRoot else { throw ProjectAccessError.grantUnavailable }
            transaction.grantID = root.id
            transaction.existingRoot = root.candidate == nil
            if transaction.existingRoot { root.children.insert(requestID) }
            try await validate(root)
            try checkProfileEpoch(epoch)
            try check(transaction, requestID: requestID)
            guard !forgettingGrants.contains(root.id), revocations[root.id] == grantRevocations[root.id] else {
                throw ProjectAccessError.grantUnavailable
            }
            transaction.ready = true
            return context(root, windowID: windowID, requestID: requestID)
        } catch {
            do { try await discard(requestID: requestID, transaction: transaction) }
            catch { throw ProjectAccessError.cleanupFailed }
            throw error
        }
    }

    func projectURL(for selection: ProjectSelectionContext) async throws -> URL {
        guard !isReloading, windows[selection.windowID] == selection,
              let root = roots[selection.grantID], root.candidate == nil else {
            throw ProjectAccessError.staleSelection
        }
        try await validate(root)
        guard !isReloading, windows[selection.windowID] == selection,
              context(root, windowID: selection.windowID, requestID: selection.requestID) == selection else {
            throw ProjectAccessError.staleSelection
        }
        return root.url
    }

    func reviewedFileWriteURL(for selection: ProjectSelectionContext) async throws -> URL {
        let url = try await projectURL(for: selection)
        guard windows[selection.windowID] == selection,
              roots[selection.grantID]?.allowsSourceWrites == true else {
            throw ProjectAccessError.writeUpgradeRequired
        }
        return url
    }

    func rememberedAgentProject(for selection: ProjectSelectionContext) async throws -> RememberedAgentProject {
        let url = try await projectURL(for: selection)
        guard let root = roots[selection.grantID], !root.revoked, !forgettingGrants.contains(root.id),
              let base = root.record, base.mode == .readWrite,
              let key = NativeChatProjectReference.forFolder(url, displayName: base.displayName)?.key else {
            throw ProjectAccessError.grantUnavailable
        }
        let record: ProjectGrantRecord
        if base.allowsAgentReading {
            record = base
        } else {
            // A successful Agent Access picker can remember reading in a
            // sibling while this window retains its original browse grant.
            let records = try await rememberedGrants()
            guard windows[selection.windowID] == selection, roots[root.id] === root, !root.revoked,
                  !forgettingGrants.contains(root.id), root.record == base else { throw ProjectAccessError.grantUnavailable }
            record = records.first(where: {
                $0.allowsAgentReading && !forgettingGrants.contains($0.id) && sameSavedProjectAuthority($0, base)
            }) ?? base
        }
        let bookmark = try bookmarks.resolve(record.bookmark)
        guard !bookmark.isStale, let identity = bookmark.rootIdentity,
              bookmark.url.standardizedFileURL.path == url.standardizedFileURL.path else {
            throw ProjectError.rootContinuityUnproven
        }
        try identity.validate(root.opened)
        try root.agentLiveness.validate()
        return RememberedAgentProject(url: url, projectKey: key, record: record,
                                      identity: identity, liveness: root.agentLiveness)
    }

    /// Persist the explicit agent-read consent from the native Agent Access
    /// picker without changing the window's live project selection. The
    /// current project grant remains valid for the open window; a separate
    /// remembered grant carries the durable consent and is preferred by cold
    /// chat restoration. Editing and command hosts remain session-only.
    func rememberAgentReading(pickerURL: URL, current selection: ProjectSelectionContext) async throws {
        guard selection.persistence == .remembered, !selection.allowsAgentReading,
              windows[selection.windowID] == selection,
              !forgettingGrants.contains(selection.grantID),
              let currentRoot = roots[selection.grantID], let currentRecord = currentRoot.record else {
            if selection.allowsAgentReading, windows[selection.windowID] == selection { return }
            throw ProjectAccessError.staleSelection
        }
        let promotion = ProjectAgentReadPromotion(id: UUID(), prior: currentRecord)
        guard agentReadPromotions[selection.rootIdentity] == nil else {
            throw ProjectAccessError.selectionInProgress
        }
        agentReadPromotions[selection.rootIdentity] = promotion
        defer {
            if agentReadPromotions[selection.rootIdentity]?.id == promotion.id {
                agentReadPromotions.removeValue(forKey: selection.rootIdentity)
            }
            resumeQuiescenceWaiters()
        }

        try await validate(currentRoot)
        try requireAgentReadOwner(selection)

        // Keep this exact opened root through identity validation and durable
        // publication. Reopening the path would permit a directory replacement
        // between validation and storage.replace.
        let candidateWindow = UUID(), candidateRequest = UUID()
        do {
            let candidate = try await prepareSelection(
                pickerURL: pickerURL,
                windowID: candidateWindow,
                requestID: candidateRequest,
                persistence: .sessionOnly
            )
            try requireAgentReadOwner(selection)
            guard candidate.rootIdentity == selection.rootIdentity else {
                throw ProjectAccessError.grantUnavailable
            }

            let reference = NativeChatProjectReference.forFolder(
                currentRoot.url,
                displayName: currentRoot.displayName
            )
            guard let reference else { throw ProjectAccessError.grantUnavailable }
            let lookupWindow = UUID(), lookupRequest = UUID()
            do {
                let existing = try await prepareRememberedSelection(
                    project: reference,
                    windowID: lookupWindow,
                    requestID: lookupRequest
                )
                try requireAgentReadOwner(selection)
                let alreadyRemembered = existing.allowsAgentReading &&
                    existing.rootIdentity == selection.rootIdentity
                try await cleanupAgentReadTemporary(
                    requestID: lookupRequest,
                    windowID: lookupWindow
                )
                try requireAgentReadOwner(selection)
                if alreadyRemembered {
                    try await cleanupAgentReadTemporary(
                        requestID: candidateRequest,
                        windowID: candidateWindow
                    )
                    return
                }
            } catch {
                do {
                    try await cleanupAgentReadTemporary(
                        requestID: lookupRequest,
                        windowID: lookupWindow
                    )
                } catch {
                    throw ProjectAccessError.cleanupFailed
                }
                throw error
            }

            try requireAgentReadOwner(selection)
            let promoted = try await persistAgentReadCandidate(candidate, inheriting: currentRecord)
            try requireAgentReadOwner(selection)
            let published = try await publishSelection(promoted)
            try requireAgentReadOwner(selection)
            // A fresh temporary window has no prior selection, so this final
            // acknowledgement cannot reenter after the owner check.
            try acknowledgeAgentReadTemporary(published)
            try await closeWindow(candidateWindow)
        } catch {
            do {
                try await cleanupAgentReadTemporary(
                    requestID: candidateRequest,
                    windowID: candidateWindow
                )
            } catch {
                throw ProjectAccessError.cleanupFailed
            }
            throw error
        }
    }

    private func requireAgentReadOwner(_ selection: ProjectSelectionContext) throws {
        try Task.checkCancellation()
        guard !isReloading, windows[selection.windowID] == selection,
              let root = roots[selection.grantID], !root.revoked,
              root.candidate == nil, root.windows.contains(selection.windowID),
              root.opened.identity.fileIdentity == selection.rootIdentity,
              context(root, windowID: selection.windowID, requestID: selection.requestID) == selection else {
            throw ProjectAccessError.staleSelection
        }
    }

    /// Converts the same identity-validated, still-open session candidate into
    /// durable agent-read consent. The caller owns exact rollback on every
    /// failure or original-window retirement.
    private func persistAgentReadCandidate(
        _ selection: ProjectSelectionContext,
        inheriting prior: ProjectGrantRecord
    ) async throws
        -> ProjectSelectionContext {
        guard let transaction = pending[selection.requestID], transaction.ready,
              !transaction.published, !transaction.existingRoot,
              transaction.windowID == selection.windowID,
              let root = roots[selection.grantID], root.candidate == selection.requestID,
              root.record == nil, !root.allowsAgentReading,
              context(root, windowID: selection.windowID, requestID: selection.requestID) == selection else {
            throw ProjectAccessError.staleSelection
        }
        try check(transaction, requestID: selection.requestID)
        guard prior.ownerID == profileID, prior.id != root.id else {
            throw ProjectAccessError.staleSelection
        }
        let date = now()
        let record = try ProjectGrantRecord(
            id: root.id,
            ownerID: profileID,
            revision: 1,
            mode: prior.mode,
            // Reuse the bookmark that opened and validated the current root.
            // Creating a new bookmark from root.url here would resolve a
            // mutable pathname after suspension and could persist authority
            // for a replacement directory rather than the retained root.
            bookmark: prior.bookmark,
            displayName: prior.displayName,
            allowsAgentReading: true,
            createdAt: date,
            updatedAt: date
        )
        transaction.intendedRecord = record
        // Recovery discards only settled ready transactions. Keep this owner
        // in flight until replace has either failed or exact rollback ownership
        // is established, so recovery cannot finish before cleanup.
        transaction.ready = false
        do {
            guard try await storage.replace(record, expecting: nil) else {
                throw ProjectAccessError.metadataConflict
            }
            transaction.commitMayHaveSucceeded = true
        } catch ProjectGrantStorageError.commitUncertain {
            transaction.commitMayHaveSucceeded = true
            throw ProjectGrantStorageError.commitUncertain
        }
        try check(transaction, requestID: selection.requestID)
        root.record = record
        root.allowsAgentReading = true
        transaction.ready = true
        return context(root, windowID: selection.windowID, requestID: selection.requestID)
    }

    private func acknowledgeAgentReadTemporary(_ selection: ProjectSelectionContext) throws {
        guard let transaction = pending[selection.requestID], transaction.published,
              transaction.priorSelection == nil,
              transaction.windowID == selection.windowID,
              windows[selection.windowID] == selection else {
            throw ProjectAccessError.staleSelection
        }
        try check(transaction, requestID: selection.requestID)
        guard let root = roots[selection.grantID], !root.revoked else {
            throw ProjectAccessError.grantUnavailable
        }
        finish(selection.requestID, transaction: transaction)
        if transaction.existingRoot { root.children.remove(selection.requestID) }
    }

    private func cleanupAgentReadTemporary(requestID: UUID, windowID: UUID) async throws {
        var failed = false
        // This helper runs only after the promotion's current await has
        // settled, so it can claim rollback directly even when recovery marked
        // the transaction non-ready during the durable write. The public
        // cancelSelection path deliberately leaves non-ready preparation to
        // its owning task and therefore cannot own this cleanup.
        if let transaction = pending[requestID], transaction.windowID == windowID {
            do { try await discard(requestID: requestID, transaction: transaction) }
            catch { failed = true }
        }
        do { try await closeWindow(windowID) }
        catch { failed = true }
        if failed { throw ProjectAccessError.cleanupFailed }
    }

    /// Reuse the actual approved OS root for a sealed native Save request.
    /// Legacy read-only grants require a project-level upgrade, never a new
    /// temporary folder picker for every file.
    func selectApprovedProjectFolder(for request: ProjectFileWriteSelectionRequest,
                                     context: ProjectFileWriteConsentContext) async throws -> ProjectFileWriteSelectionCallback? {
        guard let registered = fileWriteSelections[request.key.requestID], registered.key == request.key,
              registered.context == context, let root = roots[context.selection.grantID] else {
            throw ProjectAccessError.staleSelection
        }
        let epoch = profileEpoch
        try checkFileWriteContext(context: context, expectedProfileEpoch: epoch, expectedRootEpoch: root.epoch)
        try await validate(root)
        guard fileWriteSelections[request.key.requestID] === registered else { throw ProjectAccessError.staleSelection }
        try checkFileWriteContext(context: context, expectedProfileEpoch: epoch, expectedRootEpoch: root.epoch)
        guard root.allowsSourceWrites else { throw ProjectAccessError.writeUpgradeRequired }
        return try request.selectedProjectFolder(root.url)
    }

    func publishSelection(_ selection: ProjectSelectionContext) async throws -> ProjectSelectionContext {
        guard let transaction = pending[selection.requestID], transaction.windowID == selection.windowID,
              transaction.ready, !transaction.published, let root = roots[selection.grantID],
              (transaction.existingRoot ? root.candidate == nil : root.candidate == selection.requestID),
              context(root, windowID: selection.windowID, requestID: selection.requestID) == selection else {
            throw ProjectAccessError.staleSelection
        }
        try check(transaction, requestID: selection.requestID)
        try await validate(root)
        try check(transaction, requestID: selection.requestID)
        guard !transaction.published,
              transaction.existingRoot ? root.candidate == nil : root.candidate == selection.requestID else {
            throw ProjectAccessError.staleSelection
        }
        let old = windows[selection.windowID]
        if let old, old != selection {
            invalidateFileWriteLiveness { entry in entry.context.selection == old }
            invalidateRepositoryIndexLiveness { $0.authorization.selection == old }
        }
        root.windows.insert(selection.windowID); root.candidate = nil
        windows[selection.windowID] = selection
        transaction.priorSelection = old; transaction.published = true
        // The old root stays retained until the UI acknowledges its exact new
        // selection. Cancellation in this await-to-UI gap can still restore it.
        return selection
    }

    func acknowledgeSelection(_ selection: ProjectSelectionContext) async throws {
        guard let transaction = pending[selection.requestID], transaction.published,
              transaction.windowID == selection.windowID, windows[selection.windowID] == selection else {
            throw ProjectAccessError.staleSelection
        }
        try check(transaction, requestID: selection.requestID)
        guard let root = roots[selection.grantID], !root.revoked else { throw ProjectAccessError.grantUnavailable }
        finish(selection.requestID, transaction: transaction)
        if transaction.existingRoot { root.children.remove(selection.requestID) }
        if let prior = transaction.priorSelection, prior.grantID != selection.grantID,
           let previous = roots[prior.grantID] {
            previous.windows.remove(selection.windowID); await releaseIfUnused(previous)
        }
    }

    /// If preparation is in flight, it observes cancellation after its await and
    /// performs exact rollback before the window may begin another selection.
    func cancelSelection(requestID: UUID, windowID: UUID) async throws {
        guard let transaction = pending[requestID], transaction.windowID == windowID,
              windowPending[windowID] == requestID else { return }
        checkpoint(.cancellationEntered(requestID))
        transaction.cancelled = true
        if transaction.ready || transaction.rollbackTask != nil {
            do { try await discard(requestID: requestID, transaction: transaction) }
            catch { throw ProjectAccessError.cleanupFailed }
        }
    }

    /// A published creator can still roll back until acknowledgment. Do not
    /// let another window adopt that root while the creator can revoke it.
    private func isShareable(_ root: Root) -> Bool {
        roots[root.id] === root && !root.revoked && root.candidate == nil && !pending.values.contains {
            $0.grantID == root.id && !$0.existingRoot
        }
    }

    /// Reuses a still-authorized live grant; never resolves a cold saved bookmark.
    func attach(grantID: ProjectGrantID, to windowID: UUID) async throws -> ProjectSelectionContext {
        guard !isReloading, windowPending[windowID] == nil, let root = roots[grantID], isShareable(root),
              !root.windows.isEmpty else { throw ProjectAccessError.grantUnavailable }
        let epoch = windowEpochs[windowID]
        try await validate(root)
        guard !isReloading, windowEpochs[windowID] == epoch, windowPending[windowID] == nil, isShareable(root) else { throw ProjectAccessError.selectionInProgress }
        let old = windows[windowID]
        let selection = context(root, windowID: windowID, requestID: UUID())
        if let old, old != selection {
            invalidateFileWriteLiveness { entry in entry.context.selection == old }
            invalidateRepositoryIndexLiveness { $0.authorization.selection == old }
        }
        root.windows.insert(windowID); windows[windowID] = selection
        if let old, old.grantID != grantID, let previous = roots[old.grantID] {
            previous.windows.remove(windowID); await releaseIfUnused(previous)
        }
        return selection
    }

    func childLease(grantID: ProjectGrantID, windowID: UUID) async throws -> any ProjectReaderRootLease {
        guard let root = roots[grantID], windows[windowID]?.grantID == grantID, root.windows.contains(windowID) else {
            throw ProjectAccessError.grantUnavailable
        }
        let revision = root.revision
        try await validate(root)
        guard root.revision == revision, root.windows.contains(windowID), windows[windowID]?.grantID == grantID else {
            throw ProjectAccessError.grantUnavailable
        }
        let id = UUID()
        root.children.insert(id)
        return ChildLease(id: id, root: root, windowID: windowID, service: self)
    }

    /// Content authority is a separate, single-use explicit human action. The
    /// metadata grant and EditorSourceBinding alone cannot reach this method.
    func contentLease(authorization: ProjectFileReadAuthorization) async throws -> any ProjectContentReadLease {
        try authorization.claimMint()
        let epoch = profileEpoch
        try await authorization.validateOwner()
        try checkContentContext(authorization, epoch: epoch)
        let child = try await childLease(grantID: authorization.source.grantID,
                                         windowID: authorization.source.windowID)
        do {
            try await authorization.validateOwner()
            try checkContentContext(authorization, epoch: epoch)
            return ContentLease(child: child, authorization: authorization, epoch: epoch, service: self)
        } catch {
            await child.close()
            throw error
        }
    }

    func repositoryReadLease(authorization: ProjectRepositoryReadAuthorization) async throws -> any ProjectRepositoryReadLease {
        try authorization.claimMint()
        let epoch = profileEpoch
        try await authorization.validateOwner()
        try checkRepositoryReadContext(authorization, epoch: epoch)
        let selection = authorization.selection
        let child = try await childLease(grantID: selection.grantID, windowID: selection.windowID)
        do {
            try await validateRepositoryRead(authorization, epoch: epoch, child: child)
            return RepositoryReadLease(child: child, authorization: authorization, epoch: epoch, service: self)
        } catch {
            await child.close()
            throw error
        }
    }

    /// Separate local language-service authority. Repository/agent scopes and
    /// saved selection values cannot construct this sealed authorization.
    func languageServiceReadLease(authorization: ProjectLanguageServiceReadAuthorization) async throws -> any ProjectLanguageServiceReadLease {
        try authorization.claimMint()
        let epoch = profileEpoch
        try await authorization.validateOwner()
        try checkLanguageServiceReadContext(authorization, epoch: epoch)
        let selected = authorization.selection
        let child = try await childLease(grantID: selected.grantID, windowID: selected.windowID)
        do {
            try await validateLanguageServiceRead(authorization, epoch: epoch, child: child)
            return LanguageServiceReadLease(child: child, authorization: authorization, epoch: epoch, service: self)
        } catch {
            await child.close()
            throw error
        }
    }

    /// Registers the immutable native owner and original root child BEFORE
    /// the first await. No index/object bytes are written by admission. The
    /// caller must acquire the shared repository reservation before preparation
    /// or publication; a failed factory never strands an unreturned reservation.
    func indexWriteLease(authorization: ProjectRepositoryIndexAuthorization,
                         owner: any NativeGitRepositoryWriterOwner) async throws
        -> any ProjectRepositoryIndexWriteLease {
        try authorization.claimMint()
        let selected = authorization.selection
        guard !owner.isSettled, !indexAdmissions.values.contains(where: { $0.owner === owner }),
              !isReloading, let root = roots[selected.grantID], root.candidate == nil else {
            throw ProjectAccessError.staleSelection
        }
        guard root.allowsSourceWrites else { throw ProjectAccessError.writeUpgradeRequired }
        let entry = RepositoryIndexAdmission(authorization: authorization, owner: owner,
                                             profileEpoch: profileEpoch, rootEpoch: root.epoch)
        try checkRepositoryIndexContext(entry, requiringRegistration: false)
        root.children.insert(entry.id)
        indexAdmissions[entry.id] = entry
        do {
            try await validateRepositoryIndexAdmission(entry)
            let permit = ProjectRepositoryIndexAccessPermit(id: entry.id,
                authorization: authorization, originalPickerURL: root.url)
            let scoping = indexSecurityScoping, opener = opener, fileSystem = indexFileSystem, budget = budget
            let action = authorization.actionLiveness, serviceLeaf = entry.liveness
            let worker = Task.detached(priority: .userInitiated) {
                try ProjectRepositoryIndexWriteAccess.open(permit: permit, scoping: scoping,
                    opener: opener, fileSystem: fileSystem, budget: budget) {
                        try action.validate(); try serviceLeaf.validate()
                    }
            }
            entry.openTask = worker
            // Adopt even a late result before checking cancellation/currentness.
            entry.access = try await worker.value
            entry.openTask = nil
            try await validateRepositoryIndexAdmission(entry)
            return RepositoryIndexWriteLease(entry: entry, access: entry.access!, service: self)
        } catch {
            // Worker errors already joined their partial physical cleanup.
            entry.openTask = nil
            await closeRepositoryIndexAdmission(entry)
            throw error
        }
    }

    private func checkRepositoryIndexContext(_ entry: RepositoryIndexAdmission,
                                             requiringRegistration: Bool = true) throws {
        let selected = entry.authorization.selection
        guard !isReloading, profileEpoch == entry.profileEpoch, profileID == selected.profileID,
              windows[selected.windowID] == selected, windowPending[selected.windowID] == nil,
              let root = roots[selected.grantID], !root.revoked, root.epoch == entry.rootEpoch,
              root.candidate == nil, root.windows.contains(selected.windowID),
              root.revision == selected.grantRevision,
              root.opened.identity.fileIdentity == selected.rootIdentity,
              entry.closeTask == nil else { throw ProjectAccessError.staleSelection }
        guard root.allowsSourceWrites else { throw ProjectAccessError.writeUpgradeRequired }
        if requiringRegistration {
            guard indexAdmissions[entry.id] === entry, root.children.contains(entry.id) else {
                throw ProjectAccessError.staleSelection
            }
        }
        try entry.authorization.actionLiveness.validate()
        try entry.liveness.validate()
    }

    private func validateRepositoryIndexAdmission(_ entry: RepositoryIndexAdmission) async throws {
        do {
            try checkRepositoryIndexContext(entry)
            try await entry.authorization.validateOwner()
            try checkRepositoryIndexContext(entry)
            guard let root = roots[entry.authorization.selection.grantID] else { throw ProjectAccessError.staleSelection }
            try await validate(root)
            try checkRepositoryIndexContext(entry)
            try entry.access?.validate {
                try entry.authorization.actionLiveness.validate(); try entry.liveness.validate()
            }
            try await entry.authorization.validateOwner()
            try checkRepositoryIndexContext(entry)
        } catch {
            // Observed continuity loss is terminal for this operation, even if
            // the original directory is later restored. Retain physical access
            // until the operation's explicit drain completes.
            entry.liveness.invalidateAndWait()
            throw error
        }
    }

    private func closeRepositoryIndexAdmission(_ entry: RepositoryIndexAdmission) async {
        if let task = entry.closeTask { await task.value; return }
        entry.liveness.invalidateAndWait()
        let task = Task { await self.finishRepositoryIndexClose(entry) }
        entry.closeTask = task
        await task.value
    }

    private func finishRepositoryIndexClose(_ entry: RepositoryIndexAdmission) async {
        await entry.access?.closeAfterDrain()
        // Keep the accounting entry/owner until both independent write access
        // and the last original root child/scope have physically closed.
        if let root = roots[entry.authorization.selection.grantID] {
            root.children.remove(entry.id)
            await releaseIfUnused(root)
        }
        if indexAdmissions[entry.id] === entry { indexAdmissions.removeValue(forKey: entry.id) }
        // Break operation -> lease -> admission -> operation only after all
        // physical access/root cleanup. A caller may retain its closed lease.
        entry.access = nil
        entry.owner = nil
        resumeQuiescenceWaiters()
    }

    private func invalidateRepositoryIndexLiveness(where matches: (RepositoryIndexAdmission) -> Bool) {
        for entry in indexAdmissions.values where matches(entry) { entry.liveness.invalidateAndWait() }
    }

    /// Starts one fresh exact project-folder scope and opens no-follow
    /// root/source descriptors only
    /// after the S1a authorization has already transferred its process-wide
    /// reservation. No bookmark is created and no file bytes are changed.
    func prepareFileWriteAccess(payload: ProjectFileWriteSelectionPayload,
                                accessID: UUID,
                                permit: ProjectFileWriteAccessAdmissionPermit)
        async throws -> ProjectFileWriteAccessAdmission {
        defer { withExtendedLifetime(permit) {} }
        let authorization = payload.authorization, mint = payload.mint
        guard payload.key.authorizationID == authorization.id,
              mint.authorizationID == authorization.id,
              mint.context == authorization.context,
              mint.key == authorization.attemptKey else {
            throw ProjectAccessError.staleSelection
        }
        let context = mint.context
        let source = context.source
        guard let root = roots[source.grantID] else { throw ProjectAccessError.staleSelection }
        guard let live = fileWriteLiveness[accessID], live.context == context,
              live.profileEpoch == profileEpoch, live.rootEpoch == root.epoch else {
            throw ProjectAccessError.staleSelection
        }
        let token = ProjectFileWriteAccessLiveToken(
            accessID: accessID, profileEpoch: profileEpoch,
            rootEpoch: root.epoch, context: context,
            serviceLiveness: live.leaf)
        guard fileWriteOperations.contains(accessID) else {
            throw ProjectAccessError.staleSelection
        }
        try checkFileWriteContext(token)
        try await validate(root)
        try checkFileWriteContext(token)

        // Register the child before acquiring fresh file scope. Recovery now
        // observes this admission even if scope start or descriptor opening
        // blocks/fails, and failure cleanup removes the exact registered child.
        root.children.insert(accessID)
        let child = FileWriteChildLease(id: accessID, root: root,
            windowID: source.windowID, service: self)
        do {
            let projectGrant = try ProjectFileWriteProjectGrant(
                selectedProjectFolderURL: payload.selectedProjectFolderURL,
                expectedProjectRootURL: root.url,
                expectedRootIdentity: root.opened.identity.fileIdentity,
                source: source,
                scoping: writeSecurityScoping,
                fileSystem: writeAccessFileSystem,
                budget: budget,
                permit: permit)
            do {
                let target = try projectGrant.openSourceTarget()
                do {
                    try checkRegisteredFileWriteContext(token)
                    try target.validate(source: source)
                    return ProjectFileWriteAccessAdmission(liveToken: token, child: child,
                        target: target, projectGrant: projectGrant)
                } catch {
                    target.close()
                    throw error
                }
            } catch {
                projectGrant.close()
                throw error
            }
        } catch {
            await child.close()
            throw error
        }
    }

    func validateFileWriteAccess(token: ProjectFileWriteAccessLiveToken,
                                 child: any ProjectReaderRootLease) async throws {
        try checkRegisteredFileWriteContext(token)
        try await child.validate()
        try checkRegisteredFileWriteContext(token)
    }

    func retainFileWriteAccess(_ owner: any ProjectFileWriteAccessRetaining, id: UUID) throws {
        guard fileWriteOperations.contains(id), retainedFileWriteAccesses[id] == nil else {
            throw ProjectAccessError.staleSelection
        }
        retainedFileWriteAccesses[id] = owner
    }

    func releaseRetainedFileWriteAccess(id: UUID) {
        retainedFileWriteAccesses.removeValue(forKey: id)
        resumeQuiescenceWaiters()
    }

    /// Registers the process-reserved Mint before returning a picker request.
    /// Recovery therefore sees every pre-admission save lifetime, not only
    /// requests that have already reached descriptor admission.
    /// This actor-owned marker is installed before claimMint can suspend. It
    /// closes the last recovery race: recovery must wait even if the MainActor
    /// claim has not yet returned a Mint for registration.
    func beginFileWriteSelectionClaim(context: ProjectFileWriteConsentContext) throws -> UUID {
        let source = context.source
        guard !isReloading, let root = roots[source.grantID] else {
            throw ProjectAccessError.staleSelection
        }
        let id = UUID()
        try checkFileWriteContext(
            context: context, expectedProfileEpoch: profileEpoch,
            expectedRootEpoch: root.epoch)
        fileWriteSelectionClaims.insert(id)
        return id
    }

    func registerFileWriteSelection(_ selection: ProjectFileWriteSelectionStorage,
                                    claimID: UUID) throws {
        let context = selection.context
        let source = context.source
        guard fileWriteSelectionClaims.contains(claimID), !isReloading,
              fileWriteSelections[selection.key.requestID] == nil,
              let root = roots[source.grantID] else {
            throw ProjectAccessError.staleSelection
        }
        try checkFileWriteContext(
            context: context, expectedProfileEpoch: profileEpoch,
            expectedRootEpoch: root.epoch)
        fileWriteSelections[selection.key.requestID] = selection
        fileWriteSelectionClaims.remove(claimID)
    }

    func finishFileWriteSelectionClaim(id: UUID) {
        fileWriteSelectionClaims.remove(id)
        resumeQuiescenceWaiters()
    }

    /// There is no actor suspension between a sealed callback claim and this
    /// transition. Recovery can observe either the cancellable selection or the
    /// active write operation, never an untracked Mint-owning gap.
    func transitionFileWriteSelectionToAdmission(
        _ selection: ProjectFileWriteSelectionStorage
    ) throws -> UUID {
        guard fileWriteSelections[selection.key.requestID] === selection else {
            throw ProjectAccessError.staleSelection
        }
        let root: Root
        do {
            guard !isReloading,
                  let exactRoot = roots[selection.context.source.grantID] else {
                throw ProjectAccessError.staleSelection
            }
            root = exactRoot
            try checkFileWriteContext(
                context: selection.context,
                expectedProfileEpoch: profileEpoch,
                expectedRootEpoch: root.epoch)
        } catch {
            // The callback has already transferred its Mint, so no cancellation
            // owner remains in selection storage. Remove the exact claimed
            // marker here; the stack-owned payload then releases the envelope.
            fileWriteSelections.removeValue(forKey: selection.key.requestID)
            resumeQuiescenceWaiters()
            throw error
        }
        fileWriteSelections.removeValue(forKey: selection.key.requestID)
        let accessID = UUID()
        fileWriteOperations.insert(accessID)
        fileWriteLiveness[accessID] = ProjectFileWriteServiceLivenessEntry(
            context: selection.context, profileEpoch: profileEpoch,
            rootEpoch: root.epoch,
            leaf: fileWriteLivenessFactory())
        return accessID
    }

    /// Explicit request/callback cancellation and recovery share this exact
    /// release path. The registry entry is removed only after the Mint and its
    /// complete S0 reservation have actually been released.
    func finishFileWriteSelectionCancellation(
        key: ProjectFileWriteSelectionKey,
        cleanup: ProjectFileWriteSelectionCleanup
    ) async {
        await fileWriteSelectionCleanupCheckpoint(key.requestID)
        cleanup.release()
        if let registered = fileWriteSelections[key.requestID], registered.key == key {
            fileWriteSelections.removeValue(forKey: key.requestID)
        }
        resumeQuiescenceWaiters()
    }

    func releaseUnadmittedFileWriteOperation(id: UUID) {
        guard retainedFileWriteAccesses[id] == nil else { return }
        fileWriteLiveness.removeValue(forKey: id)?.leaf.invalidateAndWait()
        fileWriteOperations.remove(id)
        resumeQuiescenceWaiters()
    }

    private func checkRegisteredFileWriteContext(_ token: ProjectFileWriteAccessLiveToken) throws {
        guard fileWriteOperations.contains(token.accessID),
              let entry = fileWriteLiveness[token.accessID],
              entry.leaf === token.serviceLiveness,
              entry.context == token.context else {
            throw ProjectAccessError.staleSelection
        }
        try checkFileWriteContext(token)
        try token.serviceLiveness.validate()
    }

    private func checkFileWriteContext(_ token: ProjectFileWriteAccessLiveToken) throws {
        try checkFileWriteContext(
            context: token.context, expectedProfileEpoch: token.profileEpoch,
            expectedRootEpoch: token.rootEpoch)
    }

    private func checkFileWriteContext(
        context: ProjectFileWriteConsentContext,
        expectedProfileEpoch: UUID,
        expectedRootEpoch: UUID
    ) throws {
        let selection = context.selection, source = context.source
        guard !isReloading, profileEpoch == expectedProfileEpoch,
              profileID == source.profileID,
              context.paneID == source.paneID,
              windows[source.windowID] == selection,
              selection.profileID == source.profileID,
              selection.windowID == source.windowID,
              selection.grantID == source.grantID,
              selection.grantRevision == source.grantRevision,
              selection.rootIdentity == source.rootIdentity,
              let root = roots[source.grantID], root.epoch == expectedRootEpoch,
              !root.revoked, root.profileID == source.profileID,
              root.revision == source.grantRevision,
              root.opened.identity.fileIdentity == source.rootIdentity,
              root.windows.contains(source.windowID) else {
            throw ProjectAccessError.staleSelection
        }
    }

    private func checkContentContext(_ authorization: ProjectFileReadAuthorization, epoch: UUID) throws {
        let selection = authorization.selection, source = authorization.source
        guard !isReloading, profileEpoch == epoch, profileID == source.profileID,
              windows[source.windowID] == selection,
              selection.profileID == source.profileID, selection.windowID == source.windowID,
              selection.grantID == source.grantID, selection.grantRevision == source.grantRevision,
              selection.rootIdentity == source.rootIdentity else { throw ProjectAccessError.staleSelection }
    }

    private func validateContent(_ authorization: ProjectFileReadAuthorization, epoch: UUID,
                                 child: any ProjectReaderRootLease) async throws {
        try checkContentContext(authorization, epoch: epoch)
        try await authorization.validateOwner()
        try checkContentContext(authorization, epoch: epoch)
        try await child.validate()
        try checkContentContext(authorization, epoch: epoch)
        try await authorization.validateOwner()
        try checkContentContext(authorization, epoch: epoch)
    }

    private func checkRepositoryReadContext(_ authorization: ProjectRepositoryReadAuthorization, epoch: UUID) throws {
        let selected = authorization.selection
        guard !isReloading, profileEpoch == epoch, profileID == selected.profileID,
              windows[selected.windowID] == selected, windowPending[selected.windowID] == nil,
              let root = roots[selected.grantID], !root.revoked,
              root.revision == selected.grantRevision,
              root.opened.identity.fileIdentity == selected.rootIdentity else {
            throw ProjectAccessError.staleSelection
        }
        if authorization.isExplorerSearch {
            try NativeAgentProtectedPaths.fusionPrivateStorage.validateGrantRoot(
                root.url, openedRootDescriptor: root.opened.descriptor)
        }
    }

    private func checkLanguageServiceReadContext(_ authorization: ProjectLanguageServiceReadAuthorization, epoch: UUID) throws {
        let selected = authorization.selection
        guard !isReloading, profileEpoch == epoch, profileID == selected.profileID,
              windows[selected.windowID] == selected, windowPending[selected.windowID] == nil,
              let root = roots[selected.grantID], !root.revoked,
              root.revision == selected.grantRevision,
              root.opened.identity.fileIdentity == selected.rootIdentity else {
            throw ProjectAccessError.staleSelection
        }
    }

    private func validateLanguageServiceRead(_ authorization: ProjectLanguageServiceReadAuthorization, epoch: UUID,
                                             child: any ProjectReaderRootLease) async throws {
        try checkLanguageServiceReadContext(authorization, epoch: epoch)
        try await authorization.validateOwner()
        try checkLanguageServiceReadContext(authorization, epoch: epoch)
        let selected = authorization.selection
        guard child.profileID == selected.profileID, child.grantID == selected.grantID,
              child.grantRevision == selected.grantRevision, child.windowID == selected.windowID,
              child.rootIdentity == selected.rootIdentity else { throw ProjectAccessError.staleSelection }
        try await child.validate()
        try checkLanguageServiceReadContext(authorization, epoch: epoch)
        try await authorization.validateOwner()
        try checkLanguageServiceReadContext(authorization, epoch: epoch)
    }

    private func validateRepositoryRead(_ authorization: ProjectRepositoryReadAuthorization, epoch: UUID,
                                        child: any ProjectReaderRootLease) async throws {
        try checkRepositoryReadContext(authorization, epoch: epoch)
        try await authorization.validateOwner()
        try checkRepositoryReadContext(authorization, epoch: epoch)
        let selected = authorization.selection
        guard child.profileID == selected.profileID, child.grantID == selected.grantID,
              child.grantRevision == selected.grantRevision, child.windowID == selected.windowID,
              child.rootIdentity == selected.rootIdentity else { throw ProjectAccessError.staleSelection }
        try await child.validate()
        try checkRepositoryReadContext(authorization, epoch: epoch)
        try await authorization.validateOwner()
        try checkRepositoryReadContext(authorization, epoch: epoch)
    }

    func closeWindow(_ windowID: UUID) async throws {
        invalidateFileWriteLiveness { $0.context.source.windowID == windowID }
        invalidateRepositoryIndexLiveness { $0.authorization.selection.windowID == windowID }
        windowEpochs[windowID] = UUID()
        if let prior = windows.removeValue(forKey: windowID), let root = roots[prior.grantID] {
            root.windows.remove(windowID); await releaseIfUnused(root)
        }
        if let requestID = windowPending[windowID] { try await cancelSelection(requestID: requestID, windowID: windowID) }
    }

    func forget(_ prior: ProjectGrantRecord) async throws {
        let operation = try beginMetadataOperation()
        let epoch = profileEpoch
        defer { endMetadataOperation(operation) }
        guard prior.ownerID == profileID else { throw ProjectError.profileConflict }
        guard !agentReadPromotions.values.contains(where: {
            sameSavedProjectAuthority($0.prior, prior)
        }) else {
            // A promotion may be suspended before its metadata replacement
            // commits, so no candidate record/root exists yet to revoke. Never
            // report a successful forget while that publication can still land.
            throw ProjectAccessError.selectionInProgress
        }

        // Promotion deliberately preserves the already-approved bookmark and
        // creates a sibling record for durable agent reading. Forget Access is
        // a project-level user action, so reserve and revoke every record that
        // represents that exact saved authority, regardless of which duplicate
        // row initiated the action.
        var reserved = Set([prior.id])
        let liveMatches = roots.values.filter {
            guard let record = $0.record else { return false }
            return sameSavedProjectAuthority(record, prior)
        }
        reserved.formUnion(liveMatches.map(\.id))
        guard forgettingGrants.isDisjoint(with: reserved) else {
            throw ProjectAccessError.selectionInProgress
        }
        for id in reserved {
            grantRevocations[id] = UUID()
            forgettingGrants.insert(id)
        }
        defer { forgettingGrants.subtract(reserved) }
        for root in liveMatches { root.agentLiveness.invalidateAndWait() }
        for root in liveMatches { await revoke(root) }

        let loaded: ProjectGrantDocument?
        do {
            loaded = try await storage.load()
        } catch {
            recovery?.cleanupWarning = true
            throw error
        }
        try checkProfileEpoch(epoch)
        guard let document = loaded else { throw ProjectAccessError.metadataConflict }
        guard document.profileID == profileID else { throw ProjectError.profileConflict }
        guard document.grants.contains(prior) else { throw ProjectAccessError.metadataConflict }

        let records = document.grants.filter { sameSavedProjectAuthority($0, prior) }.sorted {
            if $0.allowsAgentReading != $1.allowsAgentReading { return $0.allowsAgentReading }
            return $0.id.rawValue.uuidString < $1.id.rawValue.uuidString
        }
        let additional = Set(records.map(\.id)).subtracting(reserved)
        guard forgettingGrants.isDisjoint(with: additional) else {
            throw ProjectAccessError.selectionInProgress
        }
        reserved.formUnion(additional)
        for id in additional {
            grantRevocations[id] = UUID()
            forgettingGrants.insert(id)
        }
        for record in records {
            if let root = roots[record.id], root.record == record { await revoke(root) }
        }

        do {
            for record in records {
                guard try await storage.remove(record) else {
                    throw ProjectAccessError.metadataConflict
                }
            }
        } catch {
            recovery?.cleanupWarning = true
            throw error
        }
        try checkProfileEpoch(epoch)
    }

    private func sameSavedProjectAuthority(_ lhs: ProjectGrantRecord,
                                           _ rhs: ProjectGrantRecord) -> Bool {
        lhs.ownerID == rhs.ownerID && lhs.mode == rhs.mode &&
        lhs.bookmark == rhs.bookmark && lhs.displayName == rhs.displayName
    }

    func beginProfileRecovery(recoveryID: UUID) async throws {
        if let recovery {
            guard recovery.id == recoveryID else { throw ProjectProfileRecoveryError.invalidRecovery }
            return
        }
        invalidateFileWriteLiveness { _ in true }
        invalidateRepositoryIndexLiveness { _ in true }
        for root in roots.values { root.agentLiveness.invalidateAndWait() }
        recovery = Recovery(id: recoveryID)
        profileEpoch = UUID()
        for transaction in pending.values { transaction.cancelled = true }
        for windowID in windows.keys { windowEpochs[windowID] = UUID() }
        for selection in Array(fileWriteSelections.values) {
            guard let cleanup = selection.claimRecoveryCancellation() else { continue }
            let key = selection.key
            Task { await self.finishFileWriteSelectionCancellation(key: key, cleanup: cleanup) }
        }
        for root in Array(roots.values) { await revoke(root) }
        windows.removeAll()
    }

    func drainProfileRecovery(recoveryID: UUID) async throws -> ProjectProfileDrainOutcome {
        let recovery = try matchingRecovery(recoveryID)
        if let task = recovery.drainTask { return await task.value }
        let task = Task { await self.drainOldProfileWork(recovery) }
        recovery.drainTask = task
        return await task.value
    }

    private func drainOldProfileWork(_ recovery: Recovery) async -> ProjectProfileDrainOutcome {
        for (requestID, transaction) in Array(pending) where transaction.ready {
            do { try await discard(requestID: requestID, transaction: transaction) }
            catch { recovery.cleanupWarning = true }
        }
        // Already-authorized metadata calls, exact rollback and every admitted
        // write child must settle. Revocation invalidates writes but cannot
        // release a claimed scope or descriptor before closeAfterDrain.
        if !pending.isEmpty || !metadataOperations.isEmpty || !agentReadPromotions.isEmpty ||
           !fileWriteSelectionClaims.isEmpty ||
           !fileWriteSelections.isEmpty ||
           !fileWriteOperations.isEmpty ||
           !fileWriteLiveness.isEmpty ||
           !retainedFileWriteAccesses.isEmpty || !indexAdmissions.isEmpty {
            checkpoint(.profileRecoveryWaiting(recovery.id))
            await withCheckedContinuation { quiescenceWaiters.append($0) }
        }
        recovery.drained = true
        return ProjectProfileDrainOutcome(cleanupWarning: recovery.cleanupWarning)
    }

    /// Read-only reload, separately ordered AFTER exact rollback and actual
    /// reader/child disposal. The canonical device owner is immutable: a
    /// foreign project document leaves admission latched for visible recovery.
    func reloadProfileAfterClosingRoots(recoveryID: UUID) async throws -> ProjectProfileSnapshot {
        let recovery = try matchingRecovery(recoveryID)
        guard recovery.drained, !recovery.readingSnapshot, pending.isEmpty,
              metadataOperations.isEmpty, agentReadPromotions.isEmpty,
              fileWriteSelectionClaims.isEmpty,
              fileWriteSelections.isEmpty,
              fileWriteOperations.isEmpty,
              fileWriteLiveness.isEmpty,
              retainedFileWriteAccesses.isEmpty, indexAdmissions.isEmpty,
              roots.isEmpty, windows.isEmpty else { throw ProjectProfileRecoveryError.notQuiescent }
        recovery.readingSnapshot = true; recovery.snapshotLoaded = false
        defer { recovery.readingSnapshot = false }
        let document = try await storage.load()
        guard self.recovery === recovery, pending.isEmpty, metadataOperations.isEmpty,
              agentReadPromotions.isEmpty, fileWriteSelectionClaims.isEmpty,
              fileWriteSelections.isEmpty,
              fileWriteOperations.isEmpty, fileWriteLiveness.isEmpty,
              retainedFileWriteAccesses.isEmpty, indexAdmissions.isEmpty,
              roots.isEmpty, windows.isEmpty else { throw ProjectProfileRecoveryError.notQuiescent }
        guard document == nil || document?.profileID == profileID else {
            throw ProjectError.profileConflict
        }
        recovery.snapshotLoaded = true
        return ProjectProfileSnapshot(profileID: profileID, remembered: document?.grants ?? [])
    }

    func completeProfileRecovery(recoveryID: UUID) throws {
        let recovery = try matchingRecovery(recoveryID)
        guard recovery.drained, recovery.snapshotLoaded, !recovery.readingSnapshot,
              pending.isEmpty, metadataOperations.isEmpty, agentReadPromotions.isEmpty,
              fileWriteSelectionClaims.isEmpty,
              fileWriteSelections.isEmpty,
              fileWriteOperations.isEmpty,
              fileWriteLiveness.isEmpty,
              retainedFileWriteAccesses.isEmpty, indexAdmissions.isEmpty,
              roots.isEmpty, windows.isEmpty else {
            throw ProjectProfileRecoveryError.notQuiescent
        }
        self.recovery = nil
        profileEpoch = UUID()
    }

    private func matchingRecovery(_ id: UUID) throws -> Recovery {
        guard let recovery, recovery.id == id else { throw ProjectProfileRecoveryError.invalidRecovery }
        return recovery
    }

    private func beginMetadataOperation() throws -> UUID {
        guard !isReloading else { throw ProjectAccessError.selectionInProgress }
        let id = UUID(); metadataOperations.insert(id); return id
    }
    private func endMetadataOperation(_ id: UUID) {
        metadataOperations.remove(id); resumeQuiescenceWaiters()
    }
    private func checkProfileEpoch(_ epoch: UUID) throws {
        guard !isReloading, profileEpoch == epoch else { throw ProjectError.cancelled }
    }
    private func resumeQuiescenceWaiters() {
        guard pending.isEmpty, metadataOperations.isEmpty, agentReadPromotions.isEmpty,
              fileWriteSelectionClaims.isEmpty,
              fileWriteSelections.isEmpty,
              fileWriteOperations.isEmpty,
              fileWriteLiveness.isEmpty,
              retainedFileWriteAccesses.isEmpty, indexAdmissions.isEmpty else { return }
        let waiters = quiescenceWaiters; quiescenceWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func validate(_ root: Root) async throws {
        try Task.checkCancellation()
        guard roots[root.id] === root, !root.revoked, root.profileID == profileID else { throw ProjectAccessError.grantUnavailable }
        let record = root.record
        // This read may precede child-lease/reader admission, so reader shutdown
        // alone cannot account for it. Recovery also waits for this exact call.
        let operation = try record.map { _ in try beginMetadataOperation() }
        let epoch = profileEpoch
        defer { if let operation { endMetadataOperation(operation) } }
        if let record {
            do {
                let loaded = try await storage.load()
                try checkProfileEpoch(epoch)
                guard let document = loaded, document.profileID == root.profileID,
                      document.grants.first(where: { $0.id == root.id }) == record else {
                    throw ProjectAccessError.metadataConflict
                }
            } catch let error as ProjectResourceBudget.Failure { throw error }
            catch is CancellationError { throw CancellationError() }
            catch { await revoke(root); throw error }
        }
        guard roots[root.id] === root, !root.revoked, root.profileID == profileID, root.record == record else {
            throw ProjectAccessError.grantUnavailable
        }
        do { try opener.validate(root.url, opened: root.opened, budget: budget) }
        catch let error as ProjectResourceBudget.Failure { throw error }
        catch { await revoke(root); throw error }
        try Task.checkCancellation()
    }

    private func validateChild(_ id: UUID, grantID: ProjectGrantID, revision: UInt64, windowID: UUID) async throws {
        guard let root = roots[grantID], root.children.contains(id), root.revision == revision,
              root.windows.contains(windowID), windows[windowID]?.grantID == grantID else { throw ProjectAccessError.grantUnavailable }
        try await validate(root)
        guard root.children.contains(id), root.revision == revision, root.windows.contains(windowID),
              windows[windowID]?.grantID == grantID else { throw ProjectAccessError.grantUnavailable }
    }

    private func releaseChild(_ id: UUID, grantID: ProjectGrantID) async {
        guard let root = roots[grantID] else { return }
        root.children.remove(id); await releaseIfUnused(root)
    }

    private func releaseFileWriteChild(_ id: UUID, grantID: ProjectGrantID) async {
        fileWriteLiveness.removeValue(forKey: id)?.leaf.invalidateAndWait()
        fileWriteOperations.remove(id)
        if let root = roots[grantID] {
            root.children.remove(id)
            await releaseIfUnused(root)
        }
        resumeQuiescenceWaiters()
    }

    private func check(_ transaction: Pending, requestID: UUID) throws {
        try Task.checkCancellation()
        guard pending[requestID] === transaction, !transaction.cancelled,
              windowPending[transaction.windowID] == requestID else { throw ProjectError.cancelled }
    }

    private func discard(requestID: UUID, transaction: Pending) async throws {
        if let rollback = transaction.rollbackTask {
            do { try await rollback.value; return }
            catch { recovery?.cleanupWarning = true; throw error }
        }
        // Claim rollback synchronously before the task can suspend. Every caller
        // joins the same state transition and the same cleanup success/failure.
        let rollback = Task { try await self.performDiscard(requestID: requestID, transaction: transaction) }
        transaction.rollbackTask = rollback
        do { try await rollback.value }
        catch { recovery?.cleanupWarning = true; throw error }
    }

    private func performDiscard(requestID: UUID, transaction: Pending) async throws {
        transaction.cancelled = true
        if transaction.published {
            let canRestore = windows[transaction.windowID]?.requestID == requestID
            if canRestore {
                if let current = windows[transaction.windowID] {
                    invalidateFileWriteLiveness { $0.context.selection == current }
                    invalidateRepositoryIndexLiveness { $0.authorization.selection == current }
                }
                windows.removeValue(forKey: transaction.windowID)
            }
            if let prior = transaction.priorSelection, let previous = roots[prior.grantID] {
                if canRestore && !previous.revoked { windows[transaction.windowID] = prior }
                else { previous.windows.remove(transaction.windowID); await releaseIfUnused(previous) }
            }
        }
        if let grantID = transaction.grantID, let root = roots[grantID] {
            if transaction.existingRoot {
                root.children.remove(requestID)
                if transaction.published, windows[transaction.windowID]?.grantID != root.id {
                    root.windows.remove(transaction.windowID)
                }
                await releaseIfUnused(root)
            } else {
                root.candidate = nil; await revoke(root)
            }
        }
        defer { finish(requestID, transaction: transaction) }
        if transaction.commitMayHaveSucceeded, let record = transaction.intendedRecord {
            // Rollback must run even when the initiating task was cancelled.
            let storage = storage
            do {
                try await Task.detached {
                    if try await !storage.remove(record), let document = try await storage.load(),
                       document.grants.contains(where: { $0.id == record.id }) {
                        throw ProjectAccessError.cleanupFailed
                    }
                }.value
            } catch {
                // Record the outcome before finish wakes quiescence waiters.
                recovery?.cleanupWarning = true
                throw error
            }
        }
    }

    private func finish(_ requestID: UUID, transaction: Pending) {
        if pending[requestID] === transaction { pending.removeValue(forKey: requestID) }
        if windowPending[transaction.windowID] == requestID { windowPending.removeValue(forKey: transaction.windowID) }
        resumeQuiescenceWaiters()
    }

    private func revoke(_ root: Root) async {
        root.agentLiveness.invalidateAndWait()
        invalidateFileWriteLiveness { $0.context.source.grantID == root.id }
        invalidateRepositoryIndexLiveness { $0.authorization.selection.grantID == root.id }
        root.revoked = true; root.windows.removeAll(); await releaseIfUnused(root)
    }

    private func releaseIfUnused(_ root: Root) async {
        guard roots[root.id] === root, root.windows.isEmpty, root.children.isEmpty, root.candidate == nil else { return }
        root.agentLiveness.invalidateAndWait()
        invalidateFileWriteLiveness { $0.context.source.grantID == root.id }
        invalidateRepositoryIndexLiveness { $0.authorization.selection.grantID == root.id }
        roots.removeValue(forKey: root.id)
        await root.close()
    }

    private func invalidateFileWriteLiveness(
        where matches: (ProjectFileWriteServiceLivenessEntry) -> Bool
    ) {
        for entry in fileWriteLiveness.values where matches(entry) {
            entry.leaf.invalidateAndWait()
        }
    }

    private func context(_ root: Root, windowID: UUID, requestID: UUID) -> ProjectSelectionContext {
        ProjectSelectionContext(requestID: requestID, windowID: windowID, profileID: root.profileID, grantID: root.id,
            grantRevision: root.revision, rootIdentity: root.opened.identity.fileIdentity, displayName: root.displayName,
            persistence: root.record == nil ? .sessionOnly : .remembered,
            allowsAgentReading: root.allowsAgentReading,
            allowsWorkingAgentAccess: root.allowsSourceWrites && root.hasVerifiedBookmarkIdentity,
            capturedRootDisplayPath: ProjectDisplayPath.capture(root.url), agentLiveness: root.agentLiveness)
    }

    private final class Pending {
        let windowID: UUID
        var grantID: ProjectGrantID?
        var existingRoot = false
        var intendedRecord: ProjectGrantRecord?
        var commitMayHaveSucceeded = false
        var ready = false
        var cancelled = false
        var published = false
        var priorSelection: ProjectSelectionContext?
        var rollbackTask: Task<Void, Error>?
        init(windowID: UUID) { self.windowID = windowID }
    }

    private final class Recovery {
        let id: UUID
        var cleanupWarning = false
        var drained = false
        var readingSnapshot = false
        var snapshotLoaded = false
        var drainTask: Task<ProjectProfileDrainOutcome, Never>?
        init(id: UUID) { self.id = id }
    }

    private final class Root {
        let id: ProjectGrantID
        let profileID: LocalProfileID
        let epoch = UUID()
        let agentLiveness = ProjectFileWriteLivenessLeaf()
        let url: URL
        let opened: ProjectOpenedRoot
        let scope: ProjectResourceBudget.Reservation
        let bookmarks: any SecurityScopedBookmarking
        let displayName: String
        let allowsSourceWrites: Bool
        let hasVerifiedBookmarkIdentity: Bool
        var allowsAgentReading: Bool
        var candidate: UUID?
        var record: ProjectGrantRecord?
        var windows: Set<UUID> = []
        var children: Set<UUID> = []
        var revoked = false
        private let closeLock = NSLock()
        private var closeTask: Task<Void, Never>?
        var revision: UInt64 { record?.revision ?? 1 }
        init(id: ProjectGrantID, profileID: LocalProfileID, url: URL, opened: ProjectOpenedRoot,
             scope: ProjectResourceBudget.Reservation, bookmarks: any SecurityScopedBookmarking, displayName: String,
             candidate: UUID, allowsSourceWrites: Bool = true, allowsAgentReading: Bool = false,
             hasVerifiedBookmarkIdentity: Bool = true) {
            self.id = id; self.profileID = profileID; self.url = url; self.opened = opened
            self.scope = scope; self.bookmarks = bookmarks; self.displayName = displayName; self.candidate = candidate
            self.allowsSourceWrites = allowsSourceWrites
            self.allowsAgentReading = allowsAgentReading
            self.hasVerifiedBookmarkIdentity = hasVerifiedBookmarkIdentity
        }
        func close() async {
            await makeCloseTask().value
        }
        deinit { _ = makeCloseTask() }

        private func makeCloseTask() -> Task<Void, Never> {
            closeLock.lock(); defer { closeLock.unlock() }
            if let closeTask { return closeTask }
            let opened = opened, bookmarks = bookmarks, url = url, scope = scope
            let task = Task.detached(priority: .utility) {
                opened.close()
                bookmarks.stop(url)
                scope.release()
            }
            closeTask = task
            return task
        }
    }

    /// Mutable admission fields are owned exclusively by ProjectAccessService;
    /// lease/worker references read only immutable identity and liveness leaves.
    private final class RepositoryIndexAdmission: @unchecked Sendable {
        let id = UUID()
        let authorization: ProjectRepositoryIndexAuthorization
        var owner: (any NativeGitRepositoryWriterOwner)?
        let profileEpoch: UUID
        let rootEpoch: UUID
        let liveness = ProjectRepositoryIndexLiveness()
        var openTask: Task<ProjectRepositoryIndexWriteAccess, Error>?
        var access: ProjectRepositoryIndexWriteAccess?
        var closeTask: Task<Void, Never>?
        init(authorization: ProjectRepositoryIndexAuthorization, owner: any NativeGitRepositoryWriterOwner,
             profileEpoch: UUID, rootEpoch: UUID) {
            self.authorization = authorization; self.owner = owner
            self.profileEpoch = profileEpoch; self.rootEpoch = rootEpoch
        }
    }

    private actor RepositoryIndexWriteLease: ProjectRepositoryIndexWriteLease {
        nonisolated let selection: ProjectSelectionContext
        nonisolated let intent: NativeGitIndexMutationIntent
        nonisolated let descriptor: Int32
        nonisolated let gitDescriptor: Int32
        nonisolated let linkedLayout: NativeGitRepositoryLayout?
        nonisolated let repositoryKey: NativeGitRepositoryWriterRegistry.Key
        nonisolated let actionLiveness: ProjectRepositoryIndexLiveness
        nonisolated let serviceLiveness: ProjectRepositoryIndexLiveness
        private let entry: RepositoryIndexAdmission
        private let service: ProjectAccessService
        private var claimed = false
        private var closed = false
        private var closeTask: Task<Void, Never>?
        init(entry: RepositoryIndexAdmission, access: ProjectRepositoryIndexWriteAccess, service: ProjectAccessService) {
            self.entry = entry; self.service = service
            selection = entry.authorization.selection; intent = entry.authorization.intent
            descriptor = access.descriptor; gitDescriptor = access.gitDescriptor; repositoryKey = access.repositoryKey
            linkedLayout = access.linkedLayout
            actionLiveness = entry.authorization.actionLiveness; serviceLiveness = entry.liveness
        }
        func claim() throws {
            guard !claimed, !closed else { throw ProjectAccessError.staleSelection }
            claimed = true
        }
        func validate() async throws {
            guard claimed, !closed else { throw ProjectAccessError.staleSelection }
            try await service.validateRepositoryIndexAdmission(entry)
            guard !closed else { throw ProjectAccessError.staleSelection }
        }
        func closeAfterDrain() async {
            if let task = closeTask { await task.value; return }
            closed = true
            serviceLiveness.invalidateAndWait()
            let task = Task { await service.closeRepositoryIndexAdmission(entry) }
            closeTask = task
            await task.value
        }
    }

    private actor LanguageServiceReadLease: ProjectLanguageServiceReadLease {
        nonisolated let selection: ProjectSelectionContext
        nonisolated let descriptor: Int32
        private let child: any ProjectReaderRootLease
        private let authorization: ProjectLanguageServiceReadAuthorization
        private let epoch: UUID
        private let service: ProjectAccessService
        private var claimed = false
        private var closed = false
        private var closeTask: Task<Void, Never>?

        init(child: any ProjectReaderRootLease, authorization: ProjectLanguageServiceReadAuthorization,
             epoch: UUID, service: ProjectAccessService) {
            self.child = child; self.authorization = authorization; self.epoch = epoch; self.service = service
            selection = authorization.selection; descriptor = child.descriptor
        }
        func claim() throws {
            guard !claimed, !closed else { throw ProjectAccessError.staleSelection }
            claimed = true
        }
        func validate() async throws {
            guard claimed, !closed else { throw ProjectAccessError.staleSelection }
            try await service.validateLanguageServiceRead(authorization, epoch: epoch, child: child)
            guard !closed else { throw ProjectAccessError.staleSelection }
        }
        func closeAfterDrain() async {
            if let closeTask { await closeTask.value; return }
            closed = true
            let child = child
            let task = Task { await child.close() }
            closeTask = task
            await task.value
        }
    }

    private actor RepositoryReadLease: ProjectRepositoryReadLease {
        nonisolated let selection: ProjectSelectionContext
        nonisolated let descriptor: Int32
        private let child: any ProjectReaderRootLease
        private let authorization: ProjectRepositoryReadAuthorization
        private let epoch: UUID
        private let service: ProjectAccessService
        private var claimed = false
        private var closed = false
        private var closeTask: Task<Void, Never>?

        init(child: any ProjectReaderRootLease, authorization: ProjectRepositoryReadAuthorization,
             epoch: UUID, service: ProjectAccessService) {
            self.child = child; self.authorization = authorization; self.epoch = epoch; self.service = service
            selection = authorization.selection; descriptor = child.descriptor
        }
        func claim() throws {
            guard !claimed, !closed else { throw ProjectAccessError.staleSelection }
            claimed = true
        }
        func validate() async throws {
            guard claimed, !closed else { throw ProjectAccessError.staleSelection }
            try await service.validateRepositoryRead(authorization, epoch: epoch, child: child)
            guard !closed else { throw ProjectAccessError.staleSelection }
        }
        func closeAfterDrain() async {
            if let closeTask { await closeTask.value; return }
            closed = true
            let child = child
            let task = Task { await child.close() }
            closeTask = task
            await task.value
        }
    }

    private actor ContentLease: ProjectContentReadLease {
        nonisolated let source: EditorSourceBinding
        nonisolated let descriptor: Int32
        private let child: any ProjectReaderRootLease
        private let authorization: ProjectFileReadAuthorization
        private let epoch: UUID
        private let service: ProjectAccessService
        private var claimed = false
        private var closed = false

        init(child: any ProjectReaderRootLease, authorization: ProjectFileReadAuthorization,
             epoch: UUID, service: ProjectAccessService) {
            self.child = child; self.authorization = authorization; self.epoch = epoch; self.service = service
            source = authorization.source; descriptor = child.descriptor
        }
        // A failed claim never transfers cleanup ownership. Do not perform live
        // validation here: the successful reader must own close even if stale.
        func claim() throws {
            guard !claimed, !closed else { throw ProjectAccessError.staleSelection }
            claimed = true
        }
        func validate() async throws {
            guard claimed, !closed else { throw ProjectAccessError.staleSelection }
            try await service.validateContent(authorization, epoch: epoch, child: child)
            guard !closed else { throw ProjectAccessError.staleSelection }
        }
        func close() async {
            guard !closed else { return }
            closed = true
            await child.close()
        }
    }

    private final class ChildLease: ProjectReaderRootLease {
        let profileID: LocalProfileID
        let grantID: ProjectGrantID
        let grantRevision: UInt64
        let windowID: UUID
        let rootIdentity: ProjectFileIdentity
        let descriptor: Int32
        private let id: UUID
        private let service: ProjectAccessService
        init(id: UUID, root: Root, windowID: UUID, service: ProjectAccessService) {
            self.id = id; self.service = service; self.windowID = windowID
            profileID = root.profileID; grantID = root.id; grantRevision = root.revision
            rootIdentity = root.opened.identity.fileIdentity; descriptor = root.opened.descriptor
        }
        func validate() async throws { try await service.validateChild(id, grantID: grantID, revision: grantRevision, windowID: windowID) }
        func close() async { await service.releaseChild(id, grantID: grantID) }
        deinit {
            let service = service, id = id, grantID = grantID
            Task { await service.releaseChild(id, grantID: grantID) }
        }
    }

    private final class FileWriteChildLease: ProjectReaderRootLease {
        let profileID: LocalProfileID
        let grantID: ProjectGrantID
        let grantRevision: UInt64
        let windowID: UUID
        let rootIdentity: ProjectFileIdentity
        let descriptor: Int32
        private let id: UUID
        private let service: ProjectAccessService

        init(id: UUID, root: Root, windowID: UUID, service: ProjectAccessService) {
            self.id = id; self.service = service; self.windowID = windowID
            profileID = root.profileID; grantID = root.id; grantRevision = root.revision
            rootIdentity = root.opened.identity.fileIdentity; descriptor = root.opened.descriptor
        }

        func validate() async throws {
            try await service.validateChild(id, grantID: grantID,
                                            revision: grantRevision, windowID: windowID)
        }

        func close() async { await service.releaseFileWriteChild(id, grantID: grantID) }

        deinit {
            let service = service, id = id, grantID = grantID
            Task { await service.releaseFileWriteChild(id, grantID: grantID) }
        }
    }
}

extension ProjectAccessService: ProjectContentAccessServing {}
