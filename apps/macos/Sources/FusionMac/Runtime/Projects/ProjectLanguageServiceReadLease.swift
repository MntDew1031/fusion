import Foundation

/// A native project-content read capability for the local language service.
/// Not interchangeable with a Git read lease, metadata tree or editor snapshot.
protocol ProjectLanguageServiceReadLease: Sendable {
    var selection: ProjectSelectionContext { get }
    var descriptor: Int32 { get }
    /// First claimant owns cleanup, even if later validation fails.
    func claim() async throws
    /// Recheck the live scope, project/window/profile and original descriptor.
    func validate() async throws
    /// Call only after helper, readers and pending launch work have settled.
    /// Concurrent callers join the same physical security-scope release.
    func closeAfterDrain() async
}
protocol ProjectLanguageServiceReadServing: Sendable {
    func languageServiceReadLease(authorization: ProjectLanguageServiceReadAuthorization) async throws -> any ProjectLanguageServiceReadLease
}
extension ProjectAccessService: ProjectLanguageServiceReadServing {}
