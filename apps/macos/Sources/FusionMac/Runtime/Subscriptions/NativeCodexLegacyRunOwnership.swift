import Foundation

/// Legacy stream callers still reserve the same admission slot as prepared runs.
/// Its opaque identity keeps delayed stream cancellation off a successor.
final class NativeCodexLegacyRunOwnership: @unchecked Sendable {
    let requestID: String
    private let fence: NativeWorkspacePublicationFence?
    private let lock = NSLock()
    private var admitted = false
    private var cancelled = false
    private var finished = false
    private var root: Task<Void, Never>?
    init(requestID: String, fence: NativeWorkspacePublicationFence?) { self.requestID = requestID; self.fence = fence }
    var isCancelled: Bool { lock.withLock { cancelled } }
    var isAdmitted: Bool { lock.withLock { admitted } }
    func admit() -> Bool {
        lock.withLock {
            guard !cancelled, !finished, !admitted else { return false }
            admitted = true; return true
        }
    }
    func cancel() {
        let action = lock.withLock { () -> (Bool, Task<Void, Never>?) in
            guard !finished else { return (false, nil) }
            cancelled = true; return (true, root)
        }
        if action.0 { fence?.revoke(); action.1?.cancel() }
    }
    func installRoot(_ task: Task<Void, Never>) {
        let cancel = lock.withLock {
            guard !finished else { return true }
            root = task; return cancelled
        }
        if cancel { task.cancel() }
    }
    func finish() { lock.withLock { finished = true; root = nil } }
}
