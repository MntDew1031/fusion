import FusionCore
import Observation

struct NativeRavenAgentChoice: Identifiable, Equatable {
    let id: String
    let name: String
}

/// The paired and account transports share one chat surface. Each transport owns
/// admission and model validity; the view only presents its current state.
@MainActor
protocol NativeRavenChatPresenting: AnyObject, Observable {
    var projects: [NativeDeviceLinkBody.Project] { get }
    var selectedProjectID: String? { get }
    var models: [NativeDeviceLinkBody.Model] { get }
    var selectedModel: NativeDeviceLinkBody.Model? { get }
    var supportsModels: Bool { get }
    var messages: [NativeRavenController.Message] { get }
    var presenceStatus: NativeRavenController.PresenceStatus { get }
    var isLinked: Bool { get }
    var needsPairing: Bool { get }
    var isPeerOnline: Bool { get }
    var isThinking: Bool { get }
    var canSend: Bool { get }
    var isRunActive: Bool { get }
    var decisionsSent: Set<String> { get }
    var draft: String { get set }
    var chatError: String? { get }
    var lastStartExpiredPrompt: String? { get }
    var statusText: String { get }
    var emptyStateText: String { get }
    var modelSelectionLabel: String { get }
    var canResetModelSelection: Bool { get }
    var agentChoices: [NativeRavenAgentChoice] { get }
    var selectedAgentID: String? { get }

    func selectProject(_ id: String)
    func selectModel(_ id: String)
    func resetModelSelection()
    func selectAgent(_ id: String)
    func sendDraft()
    func stop()
    func decide(approvalID: String, allow: Bool)
    func dismissChatError()
    func retryExpiredPrompt()
    func startNewChat()
}

extension NativeRavenChatPresenting {
    var needsPairing: Bool { false }
    var agentChoices: [NativeRavenAgentChoice] { [] }
    var selectedAgentID: String? { nil }
    func selectAgent(_ id: String) {}
}

extension NativeRavenController: NativeRavenChatPresenting {
    var isRunActive: Bool { activeRun != nil }
    var decisionsSent: Set<String> { activeRun?.decisionsSent ?? [] }
    var statusText: String {
        if needsPairing { return "Pair again" }
        return switch presenceStatus {
        case .online: "Online"
        case .offline: isLinked ? "Offline" : "Not linked"
        case .paused: hasPendingApproval ? "Waiting for approval" : "Paused"
        }
    }
    var emptyStateText: String {
        if needsPairing { return "Raven’s link needs repair. Pair again in Settings → Account → Linked agents." }
        if !isLinked { return "Link Raven in Settings → Account → Linked agents to chat from this Mac." }
        if !isPeerOnline { return "Raven is currently offline. Make sure Raven is running to start a chat." }
        return "Send a message to Raven. Replies stream here and approvals appear inline."
    }
    var modelSelectionLabel: String { selectedModel?.name ?? "Default model" }
    var canResetModelSelection: Bool { false }
    func resetModelSelection() {}
}
