import Foundation
import FusionCore

/// The internal namespace remains unchanged. External repositories use only the
/// audited agent recovery support root and its private git-index child. Resolving
/// a location does not confer repository write authority.
enum NativeGitIndexRecoveryLocation {
#if FUSION_QA_PROFILE
    @MainActor
#endif
    static var rootURL: URL {
#if FUSION_QA_PROFILE
        NativeQAProfile.configuration.root.appendingPathComponent("git-index", isDirectory: true)
#else
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.obsidian-raven.fusion.mac.dev.git-index", isDirectory: true)
#endif
    }

    struct Repository: Sendable {
        let url: URL
        let identity: ProjectFileIdentity
    }

    /// Call with the URL and identity from an already-authorized live lease (or
    /// the current selected project for recovery maintenance). The returned URL
    /// carries no authority; journal/store descriptor validation remains required.
    /// A fixture can pass a disposable preferredRoot and repository on a mounted
    /// disposable APFS volume, without accessing the real application directory.
    static func resolve(preferredRoot: URL, repository: Repository,
                        budget: ProjectResourceBudget,
                        check: () throws -> Void = {}) throws -> URL {
        try check()
        let project = try AgentWorkspaceRoot(url: repository.url)
        func validateProject() throws {
            try check()
            try project.validate()
            guard try ProjectDescriptorIdentity.read(project.descriptor.value).fileIdentity == repository.identity,
                  try ProjectContentPOSIXFileSystem().isLocalAPFS(project.descriptor.value) else {
                throw NativeGitRecoveryOperation.Failure.changed
            }
        }
        try validateProject()
        // Keep precisely the old internal git-index path when it is on the
        // project volume. The existing helper selects its audited exact fallback
        // only when that preferred directory is on another local APFS volume.
        let supportURL = try project.recoverySupportURL(preferred: preferredRoot)
        try validateProject()
        let support = try AgentWorkspaceRoot(url: supportURL)
        try support.validatePrivateRecoveryDirectory()
        guard support.identity.device == project.identity.device else {
            throw NativeGitRecoveryOperation.Failure.unsafeStorage
        }
        let result = supportURL == preferredRoot ? supportURL :
            supportURL.appendingPathComponent("git-index", isDirectory: true)
        guard result.path != repository.url.path,
              !result.path.hasPrefix(repository.url.path + "/") else {
            throw NativeGitRecoveryOperation.Failure.unsafeStorage
        }
        let prepared = try ProjectFileWriteRecoveryBootstrap(appRoot: result, budget: budget).prepare()
        let recovery = try AgentWorkspaceRoot(url: prepared)
        try recovery.validatePrivateRecoveryDirectory()
        guard recovery.identity.device == project.identity.device else {
            throw NativeGitRecoveryOperation.Failure.unsafeStorage
        }
        try support.validatePrivateRecoveryDirectory()
        try validateProject()
        return prepared
    }

}
