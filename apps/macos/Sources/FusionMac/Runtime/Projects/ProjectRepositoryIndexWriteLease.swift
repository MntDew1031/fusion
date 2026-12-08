import Foundation

/// Independently minted native Git access; never an upgraded read lease.
/// The successful claimant retains this lease and the action scope until all
/// actual work is drained. Descriptors are borrowed, never closed by callers.
protocol ProjectRepositoryIndexWriteLease: Sendable {
    var selection: ProjectSelectionContext { get }
    var intent: NativeGitIndexMutationIntent { get }
    var descriptor: Int32 { get }
    var gitDescriptor: Int32 { get }
    var linkedLayout: NativeGitRepositoryLayout? { get }
    var repositoryKey: NativeGitRepositoryWriterRegistry.Key { get }
    var actionLiveness: ProjectRepositoryIndexLiveness { get }
    var serviceLiveness: ProjectRepositoryIndexLiveness { get }
    func claim() async throws
    func validate() async throws
    func closeAfterDrain() async
}

extension ProjectRepositoryIndexWriteLease {
    var linkedLayout: NativeGitRepositoryLayout? { nil }
    var commonGitDescriptor: Int32 { linkedLayout?.commonDescriptor ?? gitDescriptor }
}

protocol ProjectRepositoryIndexWriteServing: Sendable {
    func indexWriteLease(authorization: ProjectRepositoryIndexAuthorization,
                         owner: any NativeGitRepositoryWriterOwner) async throws
        -> any ProjectRepositoryIndexWriteLease
}

extension ProjectAccessService: ProjectRepositoryIndexWriteServing {}

protocol ProjectRepositoryIndexSecurityScoping: Sendable {
    func start(_ originalPickerURL: URL, permit: ProjectRepositoryIndexAccessPermit) -> Bool
    func stop(_ originalPickerURL: URL)
}

struct ProjectRepositoryIndexURLSecurityScoping: ProjectRepositoryIndexSecurityScoping {
    func start(_ originalPickerURL: URL, permit: ProjectRepositoryIndexAccessPermit) -> Bool {
        defer { withExtendedLifetime(permit) {} }
        // Activates existing OS rights; it does not upgrade a read-only bookmark.
        return originalPickerURL.startAccessingSecurityScopedResource()
    }
    func stop(_ originalPickerURL: URL) { originalPickerURL.stopAccessingSecurityScopedResource() }
}
