import Foundation

/// A native local-language-services action for one acknowledged workspace.
/// This is separate from Git, agent and file-write scopes. Creating inert
/// selection/editor metadata or restoring a bookmark does not create authority.
@MainActor
final class ProjectLanguageServiceReadScope {
    let id = UUID()
    let selection: ProjectSelectionContext
    private weak var projects: ProjectWindowStore?
    private var revoked = false
    private var handlerInstalled = false
    private var revocationHandler: (@MainActor () -> Void)?

    private init(projects: ProjectWindowStore, selection: ProjectSelectionContext) {
        self.projects = projects; self.selection = selection
    }

    /// Only an explicit native enable action calls this. No current GUI caller
    /// exists; production helper launch remains gated on lifecycle review.
    static func request(in projects: ProjectWindowStore) -> ProjectLanguageServiceReadScope? {
        guard let selection = projects.selection else { return nil }
        let scope = ProjectLanguageServiceReadScope(projects: projects, selection: selection)
        guard projects.registerLanguageServiceReadScope(scope), scope.isCurrent else { return nil }
        return scope
    }

    var isCurrent: Bool { !revoked && projects?.isLanguageServiceReadScopeCurrent(self) == true }

    /// The retained service owner installs this once before starting work.
    /// Revocation freezes/cancels admission; it is not a physical drain receipt.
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
        let handler = revocationHandler; revocationHandler = nil
        handler?()
    }
    func authorizeSession() throws -> ProjectLanguageServiceReadAuthorization {
        guard isCurrent else { throw ProjectAccessError.staleSelection }
        return ProjectLanguageServiceReadAuthorization(selection: selection, scopeID: id) { [weak self] in
            self?.isCurrent == true
        }
    }
}

/// A single native lease mint, including across copies. This does not launch a
/// process. The service owner must retain the scope and enforce no replacement
/// helper until its preceding process/cache owner has physically settled.
struct ProjectLanguageServiceReadAuthorization: Sendable, CustomStringConvertible {
    let selection: ProjectSelectionContext
    let scopeID: UUID
    private let ownerIsCurrent: @MainActor @Sendable () -> Bool
    private let mint = Mint()
    fileprivate init(selection: ProjectSelectionContext, scopeID: UUID,
                     ownerIsCurrent: @escaping @MainActor @Sendable () -> Bool) {
        self.selection = selection; self.scopeID = scopeID; self.ownerIsCurrent = ownerIsCurrent
    }
    func claimMint() throws { try mint.claim() }
    func validateOwner() async throws {
        try Task.checkCancellation()
        guard await ownerIsCurrent() else { throw ProjectAccessError.staleSelection }
        try Task.checkCancellation()
    }
    var description: String { "ProjectLanguageServiceReadAuthorization([redacted])" }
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
