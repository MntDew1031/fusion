import Foundation
import FusionCore

struct NativeGitCommitRequest: Equatable, Sendable {
    let head: GitStatusSnapshot.Head
    let branch: Data?
    let indexSHA256: Data
    let message: String

    static let maximumMessageBytes = 64 * 1024
    var hasUsableMessage: Bool {
        !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            message.utf8.count <= Self.maximumMessageBytes && !message.utf8.contains(0)
    }
}

/// A batch Stage action must start from the exact index produced by its
/// predecessor. The absent index is distinct from an empty index file.
enum NativeGitExpectedIndex: Equatable, Sendable {
    case absent
    case sha256(Data)

    func matches(_ actual: Data?) -> Bool {
        switch self {
        case .absent: return actual == nil
        case .sha256(let digest): return digest.count == 32 && actual == digest
        }
    }
}

/// Inert action identity. It cannot open a project, mint a lease or publish an
/// index. Paths remain exact bytes; display spelling is never authority.
struct NativeGitIndexMutationIntent: Equatable, Sendable, CustomStringConvertible {
    enum Action: Sendable { case stage, unstage, resolve, discard, commit, createBranch, switchBranch, createWorktree, removeWorktree }
    let action: Action
    let rawPath: Data
    let statusOperationID: UUID
    let statusGeneration: UUID
    let sessionID: UUID
    let hunk: NativeGitHunkSelection?
    let discardPreview: NativeGitReadOperation.PreviewReceipt?
    let resolutionPreview: NativeGitReadOperation.PreviewReceipt?
    let commit: NativeGitCommitRequest?
    let branch: NativeGitBranchMutationRequest?
    let worktree: NativeGitWorktreeRequest?
    let expectedIndex: NativeGitExpectedIndex?

    init(action: Action, rawPath: Data, statusOperationID: UUID,
         statusGeneration: UUID, sessionID: UUID,
         hunk: NativeGitHunkSelection? = nil,
         discardPreview: NativeGitReadOperation.PreviewReceipt? = nil,
         resolutionPreview: NativeGitReadOperation.PreviewReceipt? = nil,
         expectedIndex: NativeGitExpectedIndex? = nil) throws {
        guard [.stage, .unstage, .resolve, .discard].contains(action), (action == .discard) == (discardPreview != nil),
              (action == .resolve) == (resolutionPreview != nil),
              hunk == nil || action == .stage || action == .unstage,
              expectedIndex == nil || action == .stage && hunk == nil,
              !rawPath.isEmpty, rawPath.count <= 4096,
              Data(String(decoding: rawPath, as: UTF8.self).utf8) == rawPath else {
            throw ProjectAccessError.staleSelection
        }
        let names = try rawPath.split(separator: 47, omittingEmptySubsequences: false)
            .map { try ProjectRawName(bytes: Data($0)) }
        _ = try ProjectRelativePath(components: names)
        guard !names.contains(where: { name in
            Data(name.bytes.map { (65...90).contains($0) ? $0 + 32 : $0 }) == Data(".git".utf8)
        }) else { throw ProjectAccessError.staleSelection }
        self.action = action; self.rawPath = rawPath
        self.statusOperationID = statusOperationID; self.statusGeneration = statusGeneration
        self.sessionID = sessionID
        self.hunk = hunk; self.discardPreview = discardPreview; self.resolutionPreview = resolutionPreview
        commit = nil; branch = nil; worktree = nil; self.expectedIndex = expectedIndex
    }

    init(commit: NativeGitCommitRequest, statusOperationID: UUID, statusGeneration: UUID, sessionID: UUID) {
        action = .commit
        rawPath = Data()
        self.statusOperationID = statusOperationID; self.statusGeneration = statusGeneration
        self.sessionID = sessionID
        self.commit = commit; hunk = nil; discardPreview = nil; resolutionPreview = nil; branch = nil; worktree = nil; expectedIndex = nil
    }

    init(branch: NativeGitBranchMutationRequest, statusOperationID: UUID,
         statusGeneration: UUID, sessionID: UUID) {
        action = branch.action == .create ? .createBranch : .switchBranch
        rawPath = Data(); self.statusOperationID = statusOperationID
        self.statusGeneration = statusGeneration; self.sessionID = sessionID
        self.branch = branch; commit = nil; worktree = nil; hunk = nil; discardPreview = nil; resolutionPreview = nil; expectedIndex = nil
    }

    init(worktree: NativeGitWorktreeRequest, statusOperationID: UUID,
         statusGeneration: UUID, sessionID: UUID) {
        action = worktree.action == .create ? .createWorktree : .removeWorktree
        rawPath = Data(); self.statusOperationID = statusOperationID
        self.statusGeneration = statusGeneration; self.sessionID = sessionID
        self.worktree = worktree; commit = nil; branch = nil; hunk = nil; discardPreview = nil; resolutionPreview = nil; expectedIndex = nil
    }

    var description: String { "NativeGitIndexMutationIntent([redacted])" }
}

/// One explicit native Stage/Unstage action, separate from repeatable Git read
/// access and agent permissions. No production UI caller is connected yet.
/// The future session must retain this owner through actual operation drain.
@MainActor
final class ProjectRepositoryIndexActionScope {
    let id = UUID()
    let selection: ProjectSelectionContext
    let paneID: UUID
    let intent: NativeGitIndexMutationIntent
    private let linkedPrimaryURL: URL?
    private let actionLiveness = ProjectRepositoryIndexLiveness()
    private weak var projects: ProjectWindowStore?
    private let anchorIsCurrent: @MainActor @Sendable () -> Bool
    private var revoked = false
    private var issued = false
    private var handlerInstalled = false
    private var revocationHandler: (@MainActor () -> Void)?

    private init(projects: ProjectWindowStore, selection: ProjectSelectionContext,
                 paneID: UUID, intent: NativeGitIndexMutationIntent,
                 anchorIsCurrent: @escaping @MainActor @Sendable () -> Bool) {
        self.projects = projects; self.selection = selection; self.paneID = paneID
        self.intent = intent; self.anchorIsCurrent = anchorIsCurrent
        linkedPrimaryURL = projects.linkedGitPrimaryURL(for: selection)
    }

    /// Native action entrypoint only. The session's predicate must bind the
    /// exact status operation/generation, row and live session; metadata alone
    /// is insufficient. This admission grants no filesystem security scope.
    static func request(in projects: ProjectWindowStore, paneID: UUID,
                        intent: NativeGitIndexMutationIntent,
                        anchorIsCurrent: @escaping @MainActor @Sendable () -> Bool)
        -> ProjectRepositoryIndexActionScope? {
        guard let selection = projects.selection else { return nil }
        let scope = Self(projects: projects, selection: selection, paneID: paneID,
                         intent: intent, anchorIsCurrent: anchorIsCurrent)
        guard projects.registerRepositoryIndexActionScope(scope), scope.isCurrent else {
            scope.revoke()
            return nil
        }
        return scope
    }

    var isCurrent: Bool {
        // Recheck after the supplied predicate: it can synchronously reenter
        // the native owner and start/cancel a picker or retire this pane.
        guard !revoked else { return false }
        guard projects?.isRepositoryIndexActionScopeCurrent(self) == true,
              anchorIsCurrent(), !revoked,
              projects?.isRepositoryIndexActionScopeCurrent(self) == true else {
            revoke()
            return false
        }
        return true
    }

    var isRevoked: Bool { revoked }

    @discardableResult
    func onRevocation(_ handler: @escaping @MainActor () -> Void) -> Bool {
        guard !handlerInstalled else { return false }
        handlerInstalled = true
        if !isCurrent { handler(); return true }
        revocationHandler = handler
        return true
    }

    func revoke() {
        guard !revoked else { return }
        revoked = true
        // Join an already admitted native section before cancellation callbacks.
        actionLiveness.invalidateAndWait()
        let handler = revocationHandler; revocationHandler = nil
        handler?()
    }

    func authorizeOperation() throws -> ProjectRepositoryIndexAuthorization {
        guard !issued, isCurrent, !issued else { throw ProjectAccessError.staleSelection }
        issued = true
        return ProjectRepositoryIndexAuthorization(selection: selection, paneID: paneID,
            scopeID: id, intent: intent, actionLiveness: actionLiveness, linkedPrimaryURL: linkedPrimaryURL) { [weak self] in self?.isCurrent == true }
    }

    // Authorization retains the leaf but only weakly references this scope.
    // Losing the owner must also close synchronous admission; no actor callback
    // is invoked from deinit. The future operation retains scope through drain.
    deinit { actionLiveness.invalidateAndWait() }
}

/// Copies share a single mint. Claiming reserves an attempt, including a
/// pre-cancelled attempt that must be adopted solely for cleanup; it does not
/// validate live ownership. The future project service must validate ownership
/// around every await and obtain fresh native write scope separately. This is
/// deliberately NOT a write lease or synchronous commit-admission capability.
struct ProjectRepositoryIndexAuthorization: Sendable, CustomStringConvertible {
    let selection: ProjectSelectionContext
    let paneID: UUID
    let scopeID: UUID
    let intent: NativeGitIndexMutationIntent
    let actionLiveness: ProjectRepositoryIndexLiveness
    let linkedPrimaryURL: URL?
    private let ownerIsCurrent: @MainActor @Sendable () -> Bool
    private let mint = Mint()

    fileprivate init(selection: ProjectSelectionContext, paneID: UUID, scopeID: UUID,
                     intent: NativeGitIndexMutationIntent,
                     actionLiveness: ProjectRepositoryIndexLiveness, linkedPrimaryURL: URL?,
                     ownerIsCurrent: @escaping @MainActor @Sendable () -> Bool) {
        self.selection = selection; self.paneID = paneID; self.scopeID = scopeID
        self.intent = intent; self.actionLiveness = actionLiveness
        self.linkedPrimaryURL = linkedPrimaryURL
        self.ownerIsCurrent = ownerIsCurrent
    }

    func claimMint() throws { try mint.claim() }
    func validateOwner() async throws {
        try Task.checkCancellation()
        guard await ownerIsCurrent() else { throw ProjectAccessError.staleSelection }
        try Task.checkCancellation()
    }
    var description: String { "ProjectRepositoryIndexAuthorization([redacted])" }

    private final class Mint: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() throws {
            try lock.withLock {
                guard !claimed else { throw ProjectAccessError.staleSelection }
                claimed = true
            }
        }
    }
}

@MainActor
final class WeakProjectRepositoryIndexActionScope {
    weak var value: ProjectRepositoryIndexActionScope?
    init(_ value: ProjectRepositoryIndexActionScope) { self.value = value }
}
