import Foundation
import Observation

@MainActor @Observable
final class NativeBrowserTransferReviewStore {
    private let now: () -> Date
    private let sleep: (Duration) async throws -> Void

    init(now: @escaping () -> Date = { Date() },
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.now = now
        self.sleep = sleep
    }

    private(set) var pending: BrowserTransferRequest?
    @ObservationIgnored private var continuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var current: (() -> Bool)?
    @ObservationIgnored private var expiration: Task<Void, Never>?

    func request(_ request: BrowserTransferRequest, approvalMode: NativeAgentApprovalMode = .askForApproval,
                 isCurrent: @escaping () -> Bool) async -> Bool {
        guard pending == nil, now() < request.expiresAt, isCurrent(), !Task.isCancelled else { return false }
        // A download remains in the private staging area until the person
        // chooses its exact destination in NSSavePanel. Uploads leave the Mac
        // and retain an explicit per-attempt review after the file picker.
        if approvalMode == .approveForMe, request.kind == .download {
            return now() < request.expiresAt && isCurrent() && !Task.isCancelled
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, now() < request.expiresAt, isCurrent() else {
                    continuation.resume(returning: false)
                    return
                }
                self.continuation = continuation
                current = isCurrent
                pending = request
                let remaining = request.expiresAt.timeIntervalSince(now())
                let sleep = self.sleep
                expiration = Task { [weak self] in
                    do { try await sleep(.seconds(remaining)) }
                    catch { return }
                    self?.resolve(id: request.id, approved: false)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolve(id: request.id, approved: false) }
        }
    }

    func resolve(id: UUID, approved: Bool) {
        guard pending?.id == id else { return }
        let decision = approved && pending.map { now() < $0.expiresAt } == true && current?() == true
        let completion = continuation
        expiration?.cancel()
        expiration = nil
        continuation = nil
        current = nil
        pending = nil
        completion?.resume(returning: decision)
    }

    func cancel() {
        if let id = pending?.id { resolve(id: id, approved: false) }
    }
}
