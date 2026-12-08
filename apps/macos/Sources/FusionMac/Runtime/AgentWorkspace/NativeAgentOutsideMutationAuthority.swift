import Darwin
import Foundation
import FusionCore

/// Native-owned, exact-call folder consent. It supplies no general read, command,
/// future-call, or Full access authority. Retained descriptors detect replacement
/// of a selected folder while the exact edit is awaiting review.
final class NativeAgentOutsideMutationAuthority: @unchecked Sendable {
    let requiredFolders: [URL]
    let requiresHumanConsent: Bool
    let reason: String
    private let call: NativeWorkspaceToolCall
    private let projectRoot: URL
    private let endpoints: [(raw: URL, canonical: URL)]
    private let protectedPaths: NativeAgentProtectedPaths
    private let lock = NSLock()
    private var accepted: [String: AcceptedFolder] = [:]
    private var consumed = false

    private struct AcceptedFolder {
        let root: AgentWorkspaceRoot
        let identity: ProjectFileIdentity
    }

    init(call: NativeWorkspaceToolCall, projectRoot: URL,
         protectedPaths: NativeAgentProtectedPaths = .fusionPrivateStorage,
         automaticCreationRoots: [URL]? = nil) throws {
        guard NativeAgentMutationOperation.toolNames.contains(call.toolName),
              NativeWorkspaceToolLimits.validID(call.callID), NativeWorkspaceToolLimits.validID(call.grantID) else {
            throw AgentWorkspaceFailure.invalidGrant
        }
        try call.arguments.validate(tool: call.toolName, allowAbsolutePaths: true)
        self.call = call
        self.projectRoot = NativeAgentProtectedPaths.resolveCanonicalPath(projectRoot)
        self.protectedPaths = protectedPaths
        let paths = [call.arguments.path] + (call.arguments.destination.map { [$0] } ?? [])
        endpoints = try paths.map { path in
            let value = try NativeAgentOutsideWorkspace.resolveURL(rawPath: path, projectRoot: projectRoot, protectedPaths: protectedPaths)
            try protectedPaths.validateRestrictedWrite(value.raw, projectRoot: projectRoot)
            return value
        }
        var seen: Set<String> = []
        let rootPath = self.projectRoot.path
        requiredFolders = endpoints.compactMap { endpoint in
            let path = endpoint.canonical.path
            guard path != rootPath, !path.hasPrefix(rootPath + "/") else { return nil }
            let parent = endpoint.canonical.deletingLastPathComponent()
            return seen.insert(parent.path).inserted ? parent : nil
        }
        let safeOperation = ["createFile", "createDirectory"].contains(call.toolName)
            && !NativeAgentApprovalMode.requiresScopedMutationReview(paths: endpoints.flatMap { [$0.raw.path, $0.canonical.path] })
        let roots = automaticCreationRoots ?? Self.defaultAutomaticCreationRoots
        let safeLocation = endpoints.allSatisfy { Self.isWithinAutomaticCreationRoots($0.canonical, roots: roots) }
        requiresHumanConsent = !safeOperation || !safeLocation
        if !safeLocation {
            reason = "This destination is outside temporary storage, Documents, and Downloads. Its system or application effects require your decision. Choose the exact parent folder and review the change."
        } else if !safeOperation {
            reason = "This outside-project request replaces or moves an existing item, or targets a sensitive path. Choose the exact parent folder and review the change."
        } else {
            reason = "This exact request only creates a new ordinary file or folder inside temporary storage, Documents, or Downloads; an existing item cannot be replaced."
        }
    }

    private static var defaultAutomaticCreationRoots: [URL] {
        let home = NativeAgentProtectedPaths.resolveCanonicalPath(FileManager.default.homeDirectoryForCurrentUser)
        return [
            URL(fileURLWithPath: "/private/tmp", isDirectory: true),
            NativeAgentProtectedPaths.resolveCanonicalPath(FileManager.default.temporaryDirectory),
            home.appendingPathComponent("Documents", isDirectory: true),
            home.appendingPathComponent("Downloads", isDirectory: true),
        ]
    }

    /// Callers supply native-owned data roots. Resolve only the target: a data
    /// root redirected through a symlink must not silently approve its new
    /// destination. Prefix siblings and the root itself are not descendants.
    static func isWithinAutomaticCreationRoots(_ target: URL, roots: [URL]) -> Bool {
        let path = NativeAgentProtectedPaths.resolveCanonicalPath(target).path
        return roots.contains { root in
            // Foundation standardization changes /private/tmp to /tmp,
            // while the vetted target uses its physical /private spelling.
            let prefix = root.path
            return root.isFileURL && prefix != "/" && path.hasPrefix(prefix + "/")
        }
    }

    func acceptFolder(_ url: URL) throws {
        try lock.withLock {
            guard !consumed else { throw NativeAgentMutationFailure.unavailable }
            try validateEndpoints()
            let canonical = NativeAgentProtectedPaths.resolveCanonicalPath(url)
            guard requiredFolders.contains(where: { $0.path == canonical.path }) else { throw AgentWorkspaceFailure.invalidPath }
            try accept(canonical, selectedURL: url)
        }
    }

    /// Approve for me can bind only the exact bounded create approved by its
    /// rules. This follows the same folder identity and path checks as a picker.
    func acceptAutomatically() throws {
        try lock.withLock {
            guard !consumed, !requiresHumanConsent else { throw NativeAgentMutationFailure.unavailable }
            try validateEndpoints()
            for folder in requiredFolders { try accept(folder) }
        }
    }

    func consume(for call: NativeWorkspaceToolCall, projectRoot: URL) throws {
        try lock.withLock {
            guard !consumed, self.call == call,
                  NativeAgentProtectedPaths.resolveCanonicalPath(projectRoot).path == self.projectRoot.path else {
                throw NativeAgentMutationFailure.unavailable
            }
            try validateAcceptedFolders()
            consumed = true
        }
    }

    func revalidate() throws {
        try lock.withLock {
            guard consumed else { throw NativeAgentMutationFailure.unavailable }
            try validateAcceptedFolders()
        }
    }

    private func accept(_ folder: URL, selectedURL: URL? = nil) throws {
        try protectedPaths.validateUnprotectedPath(folder)
        let root = try AgentWorkspaceRoot(url: selectedURL ?? folder)
        try protectedPaths.validateUnprotectedPath(folder, openedDescriptor: root.descriptor.value)
        let identity = try ProjectDescriptorIdentity.read(root.descriptor.value).fileIdentity
        accepted[folder.path] = .init(root: root, identity: identity)
    }

    private func validateEndpoints() throws {
        for endpoint in endpoints {
            guard NativeAgentProtectedPaths.resolveCanonicalPath(endpoint.raw).path == endpoint.canonical.path else {
                throw NativeAgentMutationFailure.conflict
            }
            try protectedPaths.validateRestrictedWrite(endpoint.raw, projectRoot: projectRoot)
        }
    }

    private func validateAcceptedFolders() throws {
        try validateEndpoints()
        for folder in requiredFolders {
            guard let retained = accepted[folder.path] else { throw NativeAgentMutationFailure.unavailable }
            try retained.root.validate()
            let current = try AgentWorkspaceRoot.openAbsoluteDirectory(folder.path)
            guard try ProjectDescriptorIdentity.read(current.value).fileIdentity == retained.identity,
                  try ProjectDescriptorIdentity.read(retained.root.descriptor.value).fileIdentity == retained.identity else {
                throw NativeAgentMutationFailure.conflict
            }
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(retained.root.descriptor.value, F_GETPATH, &path) == 0,
                  NativeAgentProtectedPaths.resolveCanonicalPath(URL(fileURLWithPath: String(cString: path))).path == folder.path else {
                throw NativeAgentMutationFailure.conflict
            }
        }
    }
}
