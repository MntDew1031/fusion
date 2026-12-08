import Foundation
import Observation

struct NativeExtensionReview: Identifiable, Equatable {
    let id = UUID()
    let server: String
    let tool: String
    let destination: String
    let arguments: String
    let reason: String
}

/// MCP annotations are supplied by the selected server. Only an explicitly
/// read-only, non-destructive tool can skip per-call review; missing or
/// contradictory annotations never turn a side-effecting call into consent.
enum NativeExtensionApprovalPolicy {
    enum Decision: Equatable {
        case automatic
        case review(reason: String)
    }

    static func decision(for tool: NativeMCPTool, mode: NativeAgentApprovalMode?) -> Decision {
        if tool.destructive { return .review(reason: "This MCP tool is marked destructive.") }
        guard tool.readOnly else { return .review(reason: "This MCP tool is not marked read-only.") }
        if mode == .askForApproval || mode == .approveForMe { return .automatic }
        return .review(reason: "This connector requires permission to send the request.")
    }
}

@MainActor @Observable final class NativeExtensionApproval {
    private(set) var pending: NativeExtensionReview?
    @ObservationIgnored private var decision: CheckedContinuation<Bool, Never>?

    func review(_ request: NativeExtensionReview) async -> Bool {
        guard pending == nil, !Task.isCancelled else { return false }
        let deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(25)) }
            catch { return }
            self?.resolve(request.id, approved: false)
        }
        defer { deadline.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { next in
                guard !Task.isCancelled else { next.resume(returning: false); return }
                pending = request
                decision = next
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolve(request.id, approved: false) }
        }
    }

    func resolve(_ id: UUID, approved: Bool) {
        guard pending?.id == id else { return }
        let handoff = decision
        pending = nil
        decision = nil
        handoff?.resume(returning: approved)
    }
}
