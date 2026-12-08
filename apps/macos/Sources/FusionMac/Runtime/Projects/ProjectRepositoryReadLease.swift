import Foundation

/// Native-minted repository-content capability, distinct from metadata tree
/// leases and from a single-file editor preview. No arbitrary URL is exposed.
protocol ProjectRepositoryReadLease: Sendable {
    var selection: ProjectSelectionContext { get }
    var descriptor: Int32 { get }
    /// First-use ownership only. Failed claim transfers no cleanup ownership.
    func claim() async throws
    /// Recheck exact scope/selection/profile and original retained descriptor.
    func validate() async throws
    /// The successful claimant calls this only after all native readers and
    /// original child processes have settled. Revocation alone is insufficient.
    func closeAfterDrain() async
}

protocol ProjectRepositoryReadServing: Sendable {
    func repositoryReadLease(authorization: ProjectRepositoryReadAuthorization) async throws -> any ProjectRepositoryReadLease
}

extension ProjectAccessService: ProjectRepositoryReadServing {}

/// The one-shot source capability consumed by Local Worker provisioning. The
/// scope remains main-actor-bound so the window can synchronously revoke it;
/// the lease itself is the only value that crosses to the native provisioner.
@MainActor
final class NativeLocalWorkerProvisioningSource {
    let scope: ProjectRepositoryReadScope
    let lease: any ProjectRepositoryReadLease

    init(scope: ProjectRepositoryReadScope, lease: any ProjectRepositoryReadLease) {
        self.scope = scope
        self.lease = lease
    }
}

/// Fresh source authority for one explicit Local Worker Start/Resume action.
/// Durable task data cannot construct this owner or recover either capability.
/// Retaining the scope alongside the lease keeps both alive only until the
/// native runtime owner adopts and drains the lease; window invalidation still
/// revokes the scope synchronously.
@MainActor
final class NativeLocalWorkerRuntimeSource {
    let scope: ProjectRepositoryReadScope
    let lease: any ProjectRepositoryReadLease

    init(scope: ProjectRepositoryReadScope, lease: any ProjectRepositoryReadLease) {
        self.scope = scope
        self.lease = lease
    }
}
