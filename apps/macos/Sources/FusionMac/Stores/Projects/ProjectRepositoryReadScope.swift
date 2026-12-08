import Foundation

/// Created only by the native Read Git Changes action in a live project pane.
/// Keeping this scope allows refresh/preview operations without another prompt.
/// It does not confer agent, write, terminal or network authority.
@MainActor
final class ProjectRepositoryReadScope {
    let id = UUID()
    let selection: ProjectSelectionContext
    let paneID: UUID
    private weak var projects: ProjectWindowStore?
    private var revoked = false
    private var revocationHandler: (@MainActor () -> Void)?
    private var handlerInstalled = false

    private init(projects: ProjectWindowStore, selection: ProjectSelectionContext, paneID: UUID) {
        self.projects = projects; self.selection = selection; self.paneID = paneID
    }

    /// This is a native action entrypoint, never a decoded provider request or
    /// a restored bookmark. Registration checks the exact acknowledged owner.
    static func request(in projects: ProjectWindowStore, paneID: UUID) -> ProjectRepositoryReadScope? {
        guard let selection = projects.selection else { return nil }
        let scope = ProjectRepositoryReadScope(projects: projects, selection: selection, paneID: paneID)
        guard projects.registerRepositoryReadScope(scope), scope.isCurrent else { return nil }
        return scope
    }

    var isCurrent: Bool {
        !revoked && projects?.isRepositoryReadScopeCurrent(self) == true
    }

    /// The retained Git session installs its cancellation handler before
    /// starting work. Revocation closes admission synchronously; the session
    /// remains responsible for joining actual process/reader cleanup.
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

    func authorizeOperation() throws -> ProjectRepositoryReadAuthorization {
        guard isCurrent else { throw ProjectAccessError.staleSelection }
        return ProjectRepositoryReadAuthorization(selection: selection, scopeID: id, paneID: paneID) { [weak self] in
            self?.isCurrent == true
        }
    }

    /// Local Worker provisioning can take long enough that a pane-local
    /// temporary scope would otherwise disappear between minting its one-shot
    /// authorization and closing the retained repository descriptor. This
    /// intentionally keeps the native scope alive only through that lease.
    /// Project-window invalidation still finds the registered scope and calls
    /// `revoke()` synchronously, so retention never preserves authority.
    func authorizeRetainedOperation() throws -> ProjectRepositoryReadAuthorization {
        guard isCurrent else { throw ProjectAccessError.staleSelection }
        return ProjectRepositoryReadAuthorization(selection: selection, scopeID: id, paneID: paneID) { [self] in
            isCurrent
        }
    }
}

/// One mint per operation. Copies share the same claim; the scope's validity
/// cannot be reconstructed from the metadata carried alongside it.
struct ProjectRepositoryReadAuthorization: Sendable, CustomStringConvertible {
    let selection: ProjectSelectionContext
    let scopeID: UUID
    let paneID: UUID
    let isExplorerSearch: Bool
    private let ownerIsCurrent: @MainActor @Sendable () -> Bool
    private let mint = Mint()

    fileprivate init(selection: ProjectSelectionContext, scopeID: UUID, paneID: UUID, isExplorerSearch: Bool = false,
                     ownerIsCurrent: @escaping @MainActor @Sendable () -> Bool) {
        self.selection = selection; self.scopeID = scopeID; self.paneID = paneID
        self.isExplorerSearch = isExplorerSearch
        self.ownerIsCurrent = ownerIsCurrent
    }
    @MainActor
    static func explorerSearch(_ discovery: ProjectQuickOpenDiscovery) throws -> Self {
        guard discovery.purpose == .explorer, discovery.owner?.ownsDiscovery(discovery) == true else {
            throw ProjectAccessError.staleSelection
        }
        return Self(selection: discovery.selection, scopeID: discovery.tree.paneID,
                    paneID: discovery.targetPaneID, isExplorerSearch: true) { [weak discovery] in
            guard let discovery else { return false }
            return discovery.owner?.ownsDiscovery(discovery) == true
        }
    }
    func claimMint() throws { try mint.claim() }
    func validateOwner() async throws {
        try Task.checkCancellation()
        guard await ownerIsCurrent() else { throw ProjectAccessError.staleSelection }
        try Task.checkCancellation()
    }
    var description: String { "ProjectRepositoryReadAuthorization([redacted])" }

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
final class WeakProjectRepositoryReadScope {
    weak var value: ProjectRepositoryReadScope?
    init(_ value: ProjectRepositoryReadScope) { self.value = value }
}
