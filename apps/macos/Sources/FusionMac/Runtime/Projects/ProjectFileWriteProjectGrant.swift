import Foundation
import FusionCore

/// One fresh, nonpersistent project-folder authorization for a single sealed
/// source-write operation. The selected URL, scoped root descriptor and derived
/// source URL never leave this owner.
final class ProjectFileWriteProjectGrant: @unchecked Sendable {
    private let rootDescriptor: Int32
    private let rootIdentity: ProjectDescriptorIdentity

    private let selectedProjectFolderURL: URL
    private let sourceURL: URL
    private let source: EditorSourceBinding
    private let scoping: any ProjectFileWriteSecurityScoping
    private let fileSystem: any ProjectFileWriteAccessFileSystem
    private let budget: ProjectResourceBudget
    private let descriptorReservation: ProjectResourceBudget.Reservation
    private let scopeReservation: ProjectResourceBudget.Reservation
    private let permit: ProjectFileWriteAccessAdmissionPermit
    private let lock = NSLock()
    private var closed = false
    private let recoveryThreadKey = "Fusion.ProjectFileWriteProjectGrant.\(UUID().uuidString)"

    init(selectedProjectFolderURL: URL,
         expectedProjectRootURL: URL,
         expectedRootIdentity: ProjectFileIdentity,
         source: EditorSourceBinding,
         scoping: any ProjectFileWriteSecurityScoping,
         fileSystem: any ProjectFileWriteAccessFileSystem,
         budget: ProjectResourceBudget,
         permit: ProjectFileWriteAccessAdmissionPermit) throws {
        defer { withExtendedLifetime(permit) {} }
        let selectedPath = try fileSystem.rawPathComponents(of: selectedProjectFolderURL)
        let expectedPath = try fileSystem.rawPathComponents(of: expectedProjectRootURL)
        guard selectedPath == expectedPath, source.rootIdentity == expectedRootIdentity else {
            throw ProjectFileWriteAccessError.invalidSelection
        }

        let scopeReservation = try budget.reserve([.init(.rootScope)])
        guard scoping.startProjectFolderAccess(selectedProjectFolderURL, permit: permit) else {
            scopeReservation.release()
            throw ProjectFileWriteAccessError.scopeUnavailable
        }

        let descriptorReservation: ProjectResourceBudget.Reservation
        do {
            descriptorReservation = try budget.reserve([.init(.fileDescriptor)])
        } catch {
            scoping.stopProjectFolderAccess(selectedProjectFolderURL)
            scopeReservation.release()
            throw ProjectFileWriteAccessError.descriptorLimit
        }

        do {
            let descriptor = try fileSystem.openProjectDirectory(
                selectedProjectFolderURL, permit: permit)
            do {
                let metadata = try fileSystem.metadata(of: descriptor)
                guard metadata.identity.isDirectory,
                      metadata.identity.fileIdentity == expectedRootIdentity,
                      try fileSystem.isLocalAPFS(descriptor) else {
                    throw ProjectFileWriteAccessError.changed
                }
                let sourceURL = try fileSystem.sourceURL(
                    under: selectedProjectFolderURL,
                    relativePath: source.relativePath)
                self.selectedProjectFolderURL = selectedProjectFolderURL
                self.sourceURL = sourceURL
                self.source = source
                self.scoping = scoping
                self.fileSystem = fileSystem
                self.budget = budget
                self.descriptorReservation = descriptorReservation
                self.scopeReservation = scopeReservation
                self.permit = permit
                rootDescriptor = descriptor
                rootIdentity = metadata.identity
            } catch {
                fileSystem.close(descriptor)
                throw error
            }
        } catch {
            descriptorReservation.release()
            scoping.stopProjectFolderAccess(selectedProjectFolderURL)
            scopeReservation.release()
            throw error
        }
    }

    func coordinate(using coordinator: any ProjectFileWriteCoordinating,
                    _ body: () throws -> Void) throws {
        lock.lock()
        let available = !closed
        lock.unlock()
        guard available else { throw ProjectFileWriteOperationError.staleOperation }
        try withoutActuallyEscaping(body) { escapableBody in
            let call = ProjectFileWriteCoordinationCall(
                expectedURL: sourceURL, body: escapableBody)
            try coordinator.coordinate(writingItemAt: sourceURL) { coordinatedURL in
                try call.accept(coordinatedURL)
            }
            try call.requireExactlyOneCall()
        }
    }

    func openSourceTarget() throws -> ProjectFileWriteAccessTarget {
        try ProjectFileWriteAccessTarget.open(
            rootDescriptor: rootDescriptor,
            rootIdentity: rootIdentity.fileIdentity,
            source: source,
            budget: budget,
            fileSystem: fileSystem,
            permit: permit)
    }

    /// Mediates T5 through the already-tracked selected root without duplicating
    /// or handing off a descriptor. Holding this owner for the nonescaping body
    /// joins close/revocation to the complete recovery transaction.
    func withRecoveryProjectGrant(
        binding: ProjectFileWriteRecoveryProjectBinding,
        _ body: (ProjectFileWriteRecoveryProjectGrant) throws -> Void
    ) throws {
        lock.lock()
        guard !closed else {
            lock.unlock()
            throw ProjectFileWriteOperationError.staleOperation
        }
        let grant: ProjectFileWriteRecoveryProjectGrant
        do {
            grant = try ProjectFileWriteRecoveryProjectGrant(
                binding: binding,
                borrowingRootDescriptor: rootDescriptor,
                budget: budget)
        } catch {
            lock.unlock()
            throw error
        }
        Thread.current.threadDictionary[recoveryThreadKey] = true
        defer { Thread.current.threadDictionary.removeObject(forKey: recoveryThreadKey) }
        do {
            try body(grant)
            grant.close()
            lock.unlock()
        } catch {
            grant.close()
            lock.unlock()
            throw error
        }
    }

    /// Reopens the selected root with O_NOFOLLOW after any coordinator wait and
    /// requires it still names the exact captured folder before source work.
    func validateSelectedRoot() throws {
        lock.lock()
        let available = !closed
        lock.unlock()
        guard available else { throw ProjectFileWriteOperationError.staleOperation }
        try validateSelectedRootUnlocked()
    }

    func validateRecoveryRoot() throws {
        guard Thread.current.threadDictionary[recoveryThreadKey] as? Bool == true else {
            throw ProjectFileWriteOperationError.staleOperation
        }
        try validateSelectedRootUnlocked()
    }

    private func validateSelectedRootUnlocked() throws {
        let reservation: ProjectResourceBudget.Reservation
        do { reservation = try budget.reserve([.init(.fileDescriptor)]) }
        catch { throw ProjectFileWriteAccessError.descriptorLimit }
        do {
            let probe = try fileSystem.openProjectDirectory(
                selectedProjectFolderURL, permit: permit)
            defer { fileSystem.close(probe) }
            let actual = try fileSystem.metadata(of: probe)
            guard actual.identity == rootIdentity,
                  try fileSystem.isLocalAPFS(probe) else {
                throw ProjectFileWriteAccessError.changed
            }
        } catch {
            reservation.release()
            throw error
        }
        reservation.release()
    }

    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        lock.unlock()
        fileSystem.close(rootDescriptor)
        descriptorReservation.release()
        scoping.stopProjectFolderAccess(selectedProjectFolderURL)
        scopeReservation.release()
    }

    deinit { close() }
}

/// Exact synchronous coordinator-call validation. It is module-private but
/// has no way to construct or retain folder authority.
final class ProjectFileWriteCoordinationCall {
    private let lock = NSLock()
    private let expectedURL: URL
    private let body: () throws -> Void
    private var calls = 0
    private var invalidAttempt = false

    init(expectedURL: URL, body: @escaping () throws -> Void) {
        self.expectedURL = expectedURL
        self.body = body
    }

    func accept(_ suppliedURL: URL) throws {
        lock.lock()
        guard !invalidAttempt, calls == 0, suppliedURL == expectedURL else {
            invalidAttempt = true
            lock.unlock()
            throw ProjectFileWriteOperationError.staleOperation
        }
        calls = 1
        lock.unlock()
        do {
            try body()
        } catch {
            lock.lock()
            invalidAttempt = true
            lock.unlock()
            throw error
        }
    }

    func requireExactlyOneCall() throws {
        lock.lock(); defer { lock.unlock() }
        guard calls == 1, !invalidAttempt else {
            throw ProjectFileWriteOperationError.staleOperation
        }
    }
}
