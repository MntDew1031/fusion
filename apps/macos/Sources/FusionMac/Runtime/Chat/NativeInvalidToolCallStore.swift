import Foundation

/// Session-only, bounded diagnostics. No request, model, tool or profile identity is retained.
final class NativeInvalidToolCallStore: @unchecked Sendable {
    static let shared = NativeInvalidToolCallStore()
    static let didChange = Notification.Name("NativeInvalidToolCallStore.didChange")

    private let lock = NSLock()
    private var entries: [NativeInvalidToolCallDiagnostic] = []

    var records: [NativeInvalidToolCallDiagnostic] { lock.withLock { entries } }

    func append(_ diagnostic: NativeInvalidToolCallDiagnostic) {
        lock.withLock {
            if entries.count == 32 { entries.removeFirst() }
            entries.append(diagnostic)
        }
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }
}
