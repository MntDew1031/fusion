import Foundation

protocol ProjectFileWriteCoordinatorMaking: Sendable {
    func makeCoordinator() -> any ProjectFileWriteCoordinating
}

struct ProjectFileWriteCoordinatorFactory: ProjectFileWriteCoordinatorMaking {
    func makeCoordinator() -> any ProjectFileWriteCoordinating {
        ProjectFileWriteCoordinator()
    }
}

/// A fresh instance is created for every writer execution. Coordination is an
/// ordinary content update and the accessor and its error remain synchronous.
final class ProjectFileWriteCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let coordinator = NSFileCoordinator(filePresenter: nil)

    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (_ coordinatedURL: URL) throws -> Void) throws {
        var coordinationError: NSError?
        var accessorError: Error?
        coordinator.coordinate(writingItemAt: selectedURL, options: [],
                               error: &coordinationError) { coordinatedURL in
            do { try accessor(coordinatedURL) }
            catch { accessorError = error }
        }
        if let accessorError { throw accessorError }
        if let coordinationError {
            ProjectSourceSaveDiagnostics.record(coordinationError, stage: "file coordinator")
            throw ProjectFileWriteOperationError.coordinationFailed
        }
    }
}
