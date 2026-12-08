import Darwin
import Foundation
import FusionCore

/// Opens and closes on owned workers; validation performs bounded metadata
/// checks synchronously. No Git subprocess or repository writes.
/// The service creates the permit and retains this complete resource owner.
final class ProjectRepositoryIndexWriteAccess: @unchecked Sendable {
    let descriptor: Int32
    let gitDescriptor: Int32
    let linkedLayout: NativeGitRepositoryLayout?
    let repositoryKey: NativeGitRepositoryWriterRegistry.Key
    private let root: ProjectOpenedRoot
    private let gitIdentity: ProjectDescriptorIdentity
    private let url: URL
    private let scoping: any ProjectRepositoryIndexSecurityScoping
    private let fileSystem: any ProjectContentFileSystem
    private let scopeReservation: ProjectResourceBudget.Reservation
    private let gitReservation: ProjectResourceBudget.Reservation?
    private let permit: ProjectRepositoryIndexAccessPermit
    private let lock = NSLock()
    private var closed = false
    private var closeTask: Task<Void, Never>?

    private init(root: ProjectOpenedRoot, gitDescriptor: Int32,
                 gitIdentity: ProjectDescriptorIdentity, url: URL,
                 scoping: any ProjectRepositoryIndexSecurityScoping,
                 fileSystem: any ProjectContentFileSystem,
                 scopeReservation: ProjectResourceBudget.Reservation,
                 gitReservation: ProjectResourceBudget.Reservation?,
                 linkedLayout: NativeGitRepositoryLayout? = nil,
                 permit: ProjectRepositoryIndexAccessPermit) throws {
        self.root = root; descriptor = root.descriptor; self.gitDescriptor = gitDescriptor
        self.gitIdentity = gitIdentity; self.url = url; self.scoping = scoping
        self.fileSystem = fileSystem; self.scopeReservation = scopeReservation
        self.gitReservation = gitReservation; self.permit = permit; self.linkedLayout = linkedLayout
        let common = try linkedLayout.map { try ProjectDescriptorIdentity.read($0.commonDescriptor) }
        repositoryKey = try .init(root: root.identity, gitDirectory: gitIdentity, commonDirectory: common)
    }

    static func open(permit: ProjectRepositoryIndexAccessPermit,
                     scoping: any ProjectRepositoryIndexSecurityScoping,
                     opener: any ProjectSelectedRootOpening,
                     fileSystem: any ProjectContentFileSystem,
                     budget: ProjectResourceBudget, check: () throws -> Void) throws -> Self {
        let originalPickerURL = permit.originalPickerURL, expectedRoot = permit.selection.rootIdentity
        try check()
        let scope = try budget.reserve([.init(.rootScope)])
        guard scoping.start(originalPickerURL, permit: permit) else {
            scope.release(); throw ProjectError.permissionLost
        }
        do {
            try check()
            let root = try opener.open(originalPickerURL, budget: budget)
            do {
                try check()
                guard root.identity.fileIdentity == expectedRoot,
                      try fileSystem.isLocalAPFS(root.descriptor) else { throw ProjectError.rootContinuityUnproven }
                let rootMetadata = try fileSystem.metadata(of: root.descriptor)
                try requireDirectory(rootMetadata, expected: root.identity)
                let linked = try fileSystem.metadata(at: Data(".git".utf8), in: root.descriptor)
                if linked.identity.fileType == mode_t(S_IFREG), let primary = permit.linkedPrimaryURL {
                    try check()
                    let layout = try NativeGitRepositoryLayout.open(repository: originalPickerURL,
                        checkout: root.descriptor, primaryURL: primary, budget: budget,
                        startScope: { scoping.start($0, permit: permit) }, stopScope: { scoping.stop($0) })
                    try check()
                    return try Self(root: root, gitDescriptor: layout.gitDescriptor,
                        gitIdentity: ProjectDescriptorIdentity.read(layout.gitDescriptor),
                        url: originalPickerURL, scoping: scoping, fileSystem: fileSystem,
                        scopeReservation: scope, gitReservation: nil, linkedLayout: layout, permit: permit)
                }
                guard linked.identity.isDirectory, linked.identity.device == root.identity.device,
                      linked.flags & UInt32(SF_DATALESS) == 0 else { throw ProjectError.invalidEntry }
                let gitSlot = try budget.reserve([.init(.fileDescriptor)])
                let git: Int32
                do { try check(); git = try fileSystem.openDirectory(at: Data(".git".utf8), in: root.descriptor) }
                catch { gitSlot.release(); throw error }
                do {
                    try check()
                    try requireDirectory(fileSystem.metadata(of: git), expected: linked.identity)
                    try requireDirectory(fileSystem.metadata(at: Data(".git".utf8), in: root.descriptor), expected: linked.identity)
                    try requireDirectory(fileSystem.metadata(of: root.descriptor), expected: root.identity)
                    guard try fileSystem.isLocalAPFS(git) else { throw ProjectError.unsupportedVolume }
                    try check()
                    return try Self(root: root, gitDescriptor: git, gitIdentity: linked.identity,
                        url: originalPickerURL, scoping: scoping, fileSystem: fileSystem,
                        scopeReservation: scope, gitReservation: gitSlot, permit: permit)
                } catch { fileSystem.close(git); gitSlot.release(); throw error }
            } catch { root.close(); throw error }
        } catch { scoping.stop(originalPickerURL); scope.release(); throw error }
    }

    func validate(check: () throws -> Void) throws {
        try check()
        try lock.withLock {
            guard !closed else { throw ProjectAccessError.staleSelection }
            try Self.requireDirectory(fileSystem.metadata(of: descriptor), expected: root.identity)
            try Self.requireDirectory(fileSystem.metadata(of: gitDescriptor), expected: gitIdentity)
            if let linkedLayout { try linkedLayout.revalidate() }
            else {
                try Self.requireDirectory(fileSystem.metadata(at: Data(".git".utf8), in: descriptor), expected: gitIdentity)
            }
        }
        // Never take action/service leaves while holding the resource-close
        // lock; the future commit path uses action -> service -> operation.
        try check()
    }

    /// All callers join one retained physical cleanup. This is called only
    /// after operation workers/processes stop borrowing descriptors.
    func closeAfterDrain() async { await makeCloseTask().value }

    private func makeCloseTask() -> Task<Void, Never> {
        lock.withLock {
            if let closeTask { return closeTask }
            closed = true
            let fileSystem = fileSystem, git = gitDescriptor, root = root
            let scoping = scoping, url = url, gitSlot = gitReservation, scope = scopeReservation
            let layout = linkedLayout
            let permit = permit
            let task = Task.detached(priority: .utility) {
                defer { withExtendedLifetime(permit) {} }
                if let layout { layout.closeAfterDrain() }
                else { fileSystem.close(git); gitSlot?.release() }
                root.close()
                scoping.stop(url); scope.release()
            }
            closeTask = task
            return task
        }
    }

    private static func requireDirectory(_ metadata: ProjectContentMetadata,
                                         expected: ProjectDescriptorIdentity) throws {
        guard metadata.identity == expected, metadata.identity.isDirectory,
              metadata.flags & UInt32(SF_DATALESS) == 0 else { throw ProjectError.rootContinuityUnproven }
    }
}
