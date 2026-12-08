import Foundation
import FusionCore

/// No waiting work queue and no URL/path override. The successful claim owns
/// cleanup even when cancellation or capacity failure precedes worker dispatch.
final class LocalProjectFileContentReader: ProjectFileContentReading, Sendable {
    private let budget: ProjectResourceBudget
    private let worker: ProjectFileContentWorker
    private let queue = DispatchQueue(label: "Fusion.project-content", qos: .userInitiated, attributes: .concurrent)

    init(budget: ProjectResourceBudget, fileSystem: any ProjectContentFileSystem = ProjectContentPOSIXFileSystem()) {
        self.budget = budget
        worker = ProjectFileContentWorker(fileSystem: fileSystem, budget: budget)
    }

    func read(consuming lease: any ProjectContentReadLease) async throws -> EditorDocument {
        // In particular a duplicate read cannot close the first reader's lease.
        try await lease.claim()
        let cancellation = ProjectContentCancellation()
        return try await withTaskCancellationHandler {
            var reservation: ProjectResourceBudget.Reservation?
            let result: Result<EditorTextSnapshot, Error>
            do {
                if Task.isCancelled { cancellation.cancel() }
                try cancellation.check()
                do { reservation = try budget.reserve([.init(.activeContentRead)], windowID: lease.source.windowID) }
                catch { throw ProjectFileContentError.busy }
                try await lease.validate()
                try cancellation.check()
                let snapshot = try await execute(lease, cancellation: cancellation)
                try cancellation.check()
                try await lease.validate()
                try cancellation.check()
                result = .success(snapshot)
            } catch { result = .failure(error) }
            // The worker's continuation fires only after its descriptor defers.
            // Cancellation cannot release a scope underneath a kernel call.
            await lease.close()
            reservation?.release()
            try cancellation.check()
            return EditorDocument(source: lease.source, baseline: try result.get())
        } onCancel: { cancellation.cancel() }
    }

    private func execute(_ lease: any ProjectContentReadLease, cancellation: ProjectContentCancellation) async throws -> EditorTextSnapshot {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [worker] in
                continuation.resume(with: Result {
                    try worker.read(root: lease.descriptor, source: lease.source, cancellation: cancellation)
                })
            }
        }
    }
}

final class ProjectContentCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw ProjectFileContentError.cancelled }
    }
}
