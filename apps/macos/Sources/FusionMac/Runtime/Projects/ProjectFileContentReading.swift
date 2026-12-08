import Foundation
import FusionCore

/// A separate, single-use human-content capability. A metadata root lease and
/// source observations alone cannot construct the production implementation.
protocol ProjectContentReadLease: Sendable {
    var source: EditorSourceBinding { get }
    var descriptor: Int32 { get }

    /// Atomic first-use ownership only, with no live-validation suspension after
    /// claiming. Failure transfers no ownership: the caller MUST NOT close it.
    func claim() async throws
    /// Recheck live consent owner, exact selection, epoch and retained root.
    func validate() async throws
    /// The successful claimant awaits this only after all its work/FDs stop.
    func close() async
}

protocol ProjectFileContentReading: Sendable {
    func read(consuming lease: any ProjectContentReadLease) async throws -> EditorDocument
}

/// Deliberately contains no path, file bytes or underlying OS diagnostic text.
enum ProjectFileContentError: String, Error, Equatable, Sendable {
    case changed, notRegularFile, hardLink, unsupportedVolume, unavailableContent
    case readFailed, fileDescriptorLimit, busy, cancelled
}
