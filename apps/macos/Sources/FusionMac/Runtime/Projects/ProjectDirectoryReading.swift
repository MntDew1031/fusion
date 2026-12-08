import Foundation
import FusionCore

/// One shared implementation owns scheduling/cursors across windows. start()
/// consumes its distinct child lease on every path, including thrown errors.
protocol ProjectDirectoryReading: Sendable {
    func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage
    func next(_ cursor: DirectoryCursor, expecting: ProjectCursorBinding) async throws -> DirectoryPage
    func close(_ cursor: DirectoryCursor) async
    func cancel(windowID: UUID, paneID: UUID) async
    /// Cancel and join the jobs/cursors/retired disposals captured at entry for
    /// this scope. Does not absorb later generations. Callers separately retain
    /// and join tasks still acquiring a lease before submitting reader work.
    func quiesce(windowID: UUID, paneID: UUID) async
    func shutdown() async
}
