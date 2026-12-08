import Foundation

/// Synchronous native Git action/service liveness, not filesystem authority or
/// a commit permit. Reuses the existing proven leaf without changing its locks.
/// Closed admission throws the primitive's internal
/// ProjectFileWriteOperationError.staleOperation; body errors pass through
/// unchanged. Callers must not reinterpret arbitrary body errors as revocation.
final class ProjectRepositoryIndexLiveness: @unchecked Sendable {
    private let leaf: ProjectFileWriteLivenessLeaf

    init() { leaf = ProjectFileWriteLivenessLeaf() }

    /// Internal deterministic test seam. Runs after the invalidation request is
    /// set and outside the lifecycle lock; production callers use init().
    init(invalidationCheckpointForTesting: @escaping @Sendable () -> Void) {
        leaf = ProjectFileWriteLivenessLeaf(invalidationCheckpoint: invalidationCheckpointForTesting)
    }

    func validate() throws { try leaf.validate() }

    /// Future composition order: action -> service -> operation gate. The body
    /// must remain a bounded synchronous section: no actor hops, callbacks,
    /// reentry into these leaves, hashing, fsync or process/cleanup waits.
    /// No Git commit is implemented here.
    func withAdmission<T>(_ body: () throws -> T) throws -> T {
        try leaf.withAdmission(body)
    }

    /// Closes new admissions immediately, then joins an already admitted body.
    /// Do not call from inside an admission on this same leaf.
    func invalidateAndWait() { leaf.invalidateAndWait() }
}
