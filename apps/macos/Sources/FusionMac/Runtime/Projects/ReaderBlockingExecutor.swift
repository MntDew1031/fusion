import Foundation

/// POSIX directory calls can block in the kernel. Do not occupy Swift's
/// cooperative executor with those calls: suspension here leaves actor/task
/// threads available even on a low-core Mac. Admission remains the reader's
/// responsibility, with at most four actual enumeration workers process-wide.
final class ReaderBlockingExecutor: Sendable {
    private static let contextKey = DispatchSpecificKey<Bool>()
    private let queue: DispatchQueue

    init() {
        queue = DispatchQueue(label: "com.obsidian-raven.fusion.mac.dev.directory-reader",
                              qos: .userInitiated, attributes: .concurrent)
        queue.setSpecific(key: Self.contextKey, value: true)
    }

    /// Also lets the syscall-spy tests verify the real execution boundary.
    static var isExecuting: Bool { DispatchQueue.getSpecific(key: contextKey) == true }

    func read(_ traversal: ReaderTraversal, listing: ReaderListing,
              cancellation: ReaderCancellation) async throws -> ReaderBatch {
        // Never resume early on cancellation or a timer. The caller owns all
        // reservations and the child lease until this exact callback returns.
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    try cancellation.check()
                    return try traversal.read(listing, cancellation: cancellation)
                })
            }
        }
    }

    func dispose(_ listing: ReaderListing) async {
        await withCheckedContinuation { continuation in
            queue.async {
                listing.closeDescriptors()
                continuation.resume()
            }
        }
        await listing.root.close()
    }
}
