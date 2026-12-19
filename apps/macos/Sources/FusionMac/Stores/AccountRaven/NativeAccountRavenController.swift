import Foundation
import FusionCore
import Observation

/// Observed conversation state for the current Cloud credential. Pending
/// streams and actions cannot publish results after the binding changes.
@MainActor
@Observable
final class NativeAccountRavenController: NativeRavenChatPresenting {
    enum Availability: Equatable {
        case hidden, checking, noAgent, online, offline, unavailable, unreachable, signedOut, revoked

        var label: String {
            switch self {
            case .hidden, .noAgent: "No Raven on this account"
            case .checking: "Checking Raven"
            case .online: "Online"
            case .offline: "Offline"
            case .unavailable: "Raven off or access revoked"
            case .unreachable: "Cloud connection interrupted"
            case .signedOut: "Signed out of Cloud"
            case .revoked: "Cloud access revoked"
            }
        }
    }

    struct FailedRun: Equatable {
        let time: Date
        let runSuffix: String
        let modelID: String?
        let lastFrameType: String?
        let lastSequence: Int
        let httpStatus: Int?
        let code: String

        var details: String {
            let frame = lastFrameType.map { "\($0) (seq \(lastSequence))" } ?? "None received"
            let failure = httpStatus.map { "HTTP \($0), \(code)" } ?? code
            return """
                Time \(time.formatted(date: .abbreviated, time: .standard))
                Run ending in \(runSuffix)
                Model ID \(modelID ?? "Unavailable")
                Last frame \(frame)
                Failure \(failure)
                """
        }
    }

    private struct Conversation {
        var chatID = UUID()
        var draft = ""
        var messages: [NativeRavenController.Message] = []
        var explicitModelID: String?
        var error: String?
        var expiredPrompt: String?
    }

    private struct ActiveRun {
        let start: NativeAccountRavenStart
        let agentName: String
        let modelID: String?
        var sequence = 0
        var lastFrameType: String?
        var admitted = false
        var attemptedStart = false
        var stopping = false
        var pendingDecisions: [String: Bool] = [:]

        var userMessageID: String { "user:" + start.runID.uuidString }
        var replyMessageID: String { "reply:" + start.runID.uuidString }
    }

    private(set) var availability: Availability = .hidden
    private(set) var agents: [NativeAccountRavenAgent] = []
    private(set) var selectedAgentID: String?
    private(set) var advertisesAccount = false
    private(set) var lastFailedRun: FailedRun?
    private var conversations: [String: Conversation] = [:]
    private var activeRun: ActiveRun?

    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    private var scope: NativeCredentialKey?
    @ObservationIgnored private var grantID: UUID?
    @ObservationIgnored private var bindingHasClient = false
    @ObservationIgnored private var client: (any NativeAccountRavenServing)?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var directoryRequest = UUID()
    @ObservationIgnored private var directoryTask: Task<Void, Never>?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var actionTasks: [String: Task<Void, Never>] = [:]

    init(now: @escaping @Sendable () -> Date = Date.init,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.now = now
        self.sleep = sleep
    }

    var shouldShowInSidebar: Bool { availability != .hidden }
    var prefersAccountChat: Bool { shouldShowInSidebar && availability != .noAgent }
    func presentationMatches(_ current: NativeCredentialKey?) -> Bool { scope == current }
    var agentChoices: [NativeRavenAgentChoice] { agents.map { .init(id: $0.id, name: $0.name) } }
    var statusText: String {
        if activeRun?.stopping == true { return "Stopping" }
        return hasPendingApproval ? "Waiting for approval" : availability.label
    }
    var emptyStateText: String {
        availability == .online ? "Send a message to Raven through Cloud." : availability.label + "."
    }
    var presenceStatus: NativeRavenController.PresenceStatus {
        if hasPendingApproval { return .paused }
        return availability == .online ? .online : .offline
    }

    // Account Raven has no local project grant. Its Cloud worker owns context.
    var projects: [NativeDeviceLinkBody.Project] { [] }
    var selectedProjectID: String? { nil }
    func selectProject(_ id: String) {}

    private var selectedAgent: NativeAccountRavenAgent? { agents.first { $0.id == selectedAgentID } }
    var models: [NativeDeviceLinkBody.Model] { selectedAgent?.models ?? [] }
    var supportsModels: Bool { !models.isEmpty || currentConversation?.explicitModelID != nil }
    var selectedModel: NativeDeviceLinkBody.Model? {
        if let id = currentConversation?.explicitModelID { return models.first { $0.id == id } }
        if let id = selectedAgent?.defaultModelID { return models.first { $0.id == id } }
        return nil
    }
    var modelSelectionLabel: String {
        if currentConversation?.explicitModelID != nil, selectedModel == nil { return "Model unavailable" }
        return selectedModel?.name ?? "Default model"
    }
    var canResetModelSelection: Bool { currentConversation?.explicitModelID != nil && !isRunActive }
    var messages: [NativeRavenController.Message] { currentConversation?.messages ?? [] }
    var chatError: String? { currentConversation?.error }
    var lastStartExpiredPrompt: String? { currentConversation?.expiredPrompt }
    var isLinked: Bool { selectedAgentID != nil && availability != .signedOut && availability != .revoked }
    var isPeerOnline: Bool { availability == .online }
    var isRunActive: Bool { activeRun != nil }
    var decisionsSent: Set<String> { Set(activeRun?.pendingDecisions.keys.map { $0 } ?? []) }
    var isThinking: Bool {
        guard let activeRun, !hasPendingApproval else { return false }
        return !messages.contains { $0.id == activeRun.replyMessageID && !$0.text.isEmpty }
    }
    var hasPendingApproval: Bool {
        guard isRunActive else { return false }
        return messages.contains {
            if case .approval(_, _, nil) = $0.kind { return true }
            return false
        }
    }
    var canSend: Bool {
        client != nil && isPeerOnline && !isRunActive &&
            (currentConversation?.explicitModelID == nil || selectedModel != nil)
    }

    var draft: String {
        get { currentConversation?.draft ?? "" }
        set { editConversation { $0.draft = newValue } }
    }

    private var currentConversation: Conversation? {
        selectedAgentID.flatMap { conversations[$0] }
    }

    private func editConversation(_ edit: (inout Conversation) -> Void) {
        guard let selectedAgentID, conversations[selectedAgentID] != nil else { return }
        edit(&conversations[selectedAgentID, default: Conversation()])
    }

    func bind(scope: NativeCredentialKey?, grantID: UUID?, client: (any NativeAccountRavenServing)?) {
        guard self.scope != scope || self.grantID != grantID || bindingHasClient != (client != nil) else { return }
        let wasVisible = shouldShowInSidebar
        let preserve = self.scope == scope && scope != nil && bindingHasClient && client != nil
        generation = UUID()
        directoryTask?.cancel()
        streamTask?.cancel()
        cancelActions()
        self.scope = scope
        self.grantID = grantID
        self.client = client
        bindingHasClient = client != nil
        advertisesAccount = client != nil
        if !preserve {
            lastFailedRun = nil
            activeRun = nil
            conversations = [:]
            agents = []
            selectedAgentID = nil
        }
        guard let client, scope != nil else {
            availability = scope == nil && wasVisible ? .signedOut : .hidden
            return
        }

        if !preserve { availability = .checking }
        let generation = generation
        let sleep = sleep
        directoryTask = Task { [weak self] in
            while self?.isCurrent(generation) == true {
                await self?.refreshDirectory(client, generation: generation)
                guard self?.isCurrent(generation) == true else { return }
                do { try await sleep(.seconds(12)) } catch { return }
            }
        }
        if let run = activeRun {
            let id = run.start.runID
            startStream(runID: id, initial: nil)
            // A replacement bearer resumes the same conversation and any
            // still-unconfirmed user actions for that exact run.
            if run.stopping { submitStop(runID: id, client: client) }
            for (approvalID, allow) in run.pendingDecisions {
                if approvalIsPending(approvalID, runID: id) {
                    submitDecision(approvalID, allow: allow, runID: id, client: client)
                } else {
                    activeRun?.pendingDecisions.removeValue(forKey: approvalID)
                }
            }
        }
    }

    private func isCurrent(_ generation: UUID) -> Bool {
        self.generation == generation && client != nil && !Task.isCancelled
    }

    private func refreshDirectory(_ client: any NativeAccountRavenServing, generation: UUID) async {
        let request = UUID()
        directoryRequest = request
        do {
            let discovered = try await client.agents()
            guard isCurrent(generation), directoryRequest == request else { return }
            agents = discovered
            if selectedAgentID == nil, let first = discovered.first(where: { $0.status == .online }) ?? discovered.first {
                selectAgent(first.id)
            }
            if let selectedAgent {
                availability = selectedAgent.status == .online ? .online : .offline
            } else {
                availability = selectedAgentID == nil ? .noAgent : .unavailable
            }
            if !isPeerOnline, isRunActive {
                handleRunError(availability == .offline ? "agent_offline" : "agent_unavailable")
            }
        } catch {
            guard isCurrent(generation), directoryRequest == request else { return }
            if let status = authorizationFailure(error) {
                revokePresentation(status)
            } else {
                availability = .unreachable
            }
        }
    }

    private func authorizationFailure(_ error: Error) -> Availability? {
        guard case .server(let status, let code)? = error as? NativeAccountRavenError else { return nil }
        if status == 403 || (status == 401 && code == "session_revoked") { return .revoked }
        if status == 401 { return .signedOut }
        return nil
    }

    private func revokePresentation(_ status: Availability) {
        generation = UUID()
        directoryTask?.cancel()
        streamTask?.cancel()
        cancelActions()
        client = nil
        lastFailedRun = nil
        activeRun = nil
        conversations = [:]
        agents = []
        selectedAgentID = nil
        availability = status
    }

    func selectAgent(_ id: String) {
        guard !isRunActive, let agent = agents.first(where: { $0.id == id }) else { return }
        selectedAgentID = id
        if conversations[id] == nil { conversations[id] = Conversation() }
        availability = agent.status == .online ? .online : .offline
    }

    func selectModel(_ id: String) {
        guard !isRunActive, models.contains(where: { $0.id == id }) else { return }
        editConversation { $0.explicitModelID = id }
    }

    func resetModelSelection() {
        guard canResetModelSelection else { return }
        editConversation { $0.explicitModelID = nil }
    }

    func startNewChat() {
        guard !isRunActive, let selectedAgentID else { return }
        let model = currentConversation?.explicitModelID
        conversations[selectedAgentID] = Conversation(explicitModelID: model)
    }

    func dismissChatError() { editConversation { $0.error = nil } }
    func sendDraft() { send(draft) }
    func retryExpiredPrompt() {
        if let lastStartExpiredPrompt { send(lastStartExpiredPrompt) }
    }

    private func send(_ text: String) {
        guard let agent = selectedAgent, let conversation = currentConversation,
              client != nil, isPeerOnline, !isRunActive else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard text.utf8.count <= 16_384 else {
            editConversation { $0.error = "This message is too long for Raven." }
            return
        }
        guard conversation.explicitModelID == nil || selectedModel != nil else {
            editConversation { $0.error = "The selected model is unavailable. Choose a model to send again." }
            return
        }
        let start = NativeAccountRavenStart(agentID: agent.id, runID: UUID(), chatID: conversation.chatID,
            text: text, modelID: conversation.explicitModelID, sentAt: Int64(now().timeIntervalSince1970 * 1_000))
        editConversation {
            $0.error = nil
            $0.expiredPrompt = nil
            if $0.draft == text { $0.draft = "" }
        }
        activeRun = ActiveRun(start: start, agentName: agent.name,
                              modelID: conversation.explicitModelID ?? agent.defaultModelID)
        startStream(runID: start.runID, initial: start)
    }

    private func startStream(runID: UUID, initial: NativeAccountRavenStart?) {
        guard let client else { return }
        let generation = generation
        streamTask = Task { [weak self] in
            await self?.consume(client, runID: runID, generation: generation, initial: initial)
        }
    }

    private func currentRun(_ id: UUID, generation: UUID) -> ActiveRun? {
        guard isCurrent(generation), let activeRun, activeRun.start.runID == id else { return nil }
        return activeRun
    }

    private func consume(_ client: any NativeAccountRavenServing, runID: UUID,
                         generation: UUID, initial: NativeAccountRavenStart?) async {
        var pendingStart = initial
        var interruptions = 0
        var serverFailure: (status: Int, code: String)?
        while let run = currentRun(runID, generation: generation) {
            let before = now()
            guard before.timeIntervalSince1970 * 1_000 - Double(run.start.sentAt) <= 13 * 60 * 1_000 else {
                handleRunError("run_expired")
                return
            }
            let start = pendingStart
            pendingStart = nil
            do {
                let events: AsyncThrowingStream<NativeAccountRavenEvent, Error>
                if let start {
                    activeRun?.attemptedStart = true
                    events = try await client.start(start)
                } else {
                    events = try await client.resume(runID: runID, after: run.sequence)
                }
                for try await event in events {
                    guard let current = currentRun(runID, generation: generation) else { return }
                    guard event.runID == runID, event.seq > 0, event.seq - 1 == current.sequence else {
                        throw NativeAccountRavenError.invalidResponse
                    }
                    activeRun?.sequence = event.seq
                    activeRun?.lastFrameType = event.kind.frameType
                    interruptions = 0
                    apply(event.kind)
                }
                serverFailure = nil
            } catch {
                guard currentRun(runID, generation: generation) != nil else { return }
                if let status = authorizationFailure(error) {
                    revokePresentation(status)
                    return
                }
                switch error as? NativeAccountRavenError {
                case .server(let status, let code) where status < 500 || code == "agent_offline":
                    handleRunError(code, httpStatus: status)
                    return
                case .server(let status, let code):
                    serverFailure = (status, code)
                case .invalidResponse:
                    failRun("Cloud returned an invalid Raven stream.", code: "invalid_response")
                    return
                case nil:
                    serverFailure = nil
                }
            }
            guard currentRun(runID, generation: generation) != nil else { return }

            // A normal Cloud stream rotates after 55 seconds. Only rapid
            // interruptions count toward the limit, even if Raven is quiet.
            interruptions = now().timeIntervalSince(before) >= 30 ? 0 : interruptions + 1
            guard interruptions <= 5 else {
                if let serverFailure {
                    handleRunError(serverFailure.code, httpStatus: serverFailure.status)
                } else {
                    failRun("The Raven connection ended. Cloud could not resume this run.", code: "connection_ended")
                }
                return
            }
            do { try await sleep(.milliseconds(250 * (1 << interruptions))) } catch { return }
        }
    }

    private func apply(_ kind: NativeAccountRavenEvent.Kind) {
        guard let run = activeRun else { return }
        switch kind {
        case .started:
            guard !run.admitted else { return }
            activeRun?.admitted = true
            editConversation { draft in
                draft.messages.append(.init(id: run.userMessageID, text: run.start.text, kind: .user))
            }
            if run.stopping, actionTasks["stop"] == nil, let client {
                submitStop(runID: run.start.runID, client: client)
            }
        case .reply(let text):
            guard run.admitted else { return }
            editConversation { draft in
                if let index = draft.messages.firstIndex(where: { $0.id == run.replyMessageID }) {
                    draft.messages[index].text += text
                } else {
                    draft.messages.append(.init(id: run.replyMessageID, text: text, kind: .reply(isStreaming: true)))
                }
            }
        case .approval(let id, let summary, let deadline):
            guard run.admitted else { return }
            let key = approvalMessageID(id, runID: run.start.runID)
            editConversation {
                guard !$0.messages.contains(where: { $0.id == key }) else { return }
                $0.messages.append(.init(id: key, text: summary, kind: .approval(id: id, deadline: deadline, result: nil)))
            }
        case .approvalResult(let id, let allow):
            applyDecision(id, allow: allow, runID: run.start.runID)
        case .finished(let reason):
            if reason == .failed {
                failRun("Raven's model run failed on \(run.agentName). Try again, or pick another model.",
                        code: "run_failed")
            } else {
                finish(stopped: reason == .stopped)
            }
        case .error(let code):
            handleRunError(code)
        }
    }

    private func handleRunError(_ suppliedCode: String, httpStatus: Int? = nil) {
        let code = NativeAccountRavenError.safeCode(suppliedCode)
        let message = switch code {
        case "start_expired": "That prompt took too long to reach Raven. Send it again."
        case "model_unavailable": "The selected model is unavailable. Choose a model to send again."
        case "agent_unavailable": "This Raven node is unavailable. Check that it's linked and online."
        case "agent_offline": "This Raven node is offline. Try again when it's back online."
        case "run_busy": "Raven is already replying. Try again when the reply finishes."
        case "run_failed": "Raven couldn't complete the model run. Try again, or pick another model."
        case "run_expired": "This Raven run expired. Send your message again."
        case "reply_too_large": "Raven's reply was too large for Cloud. Try asking for a shorter reply."
        case "run_not_found": "Cloud no longer has this Raven run. Send your message again."
        case "run_conflict": "This Raven run changed on Cloud. Send your message again."
        case "rate_limited": "Raven is busy. Try again in a moment."
        case "account_raven_disabled": "Account Raven is turned off on this Cloud server."
        default: "Raven couldn't finish the reply (code: \(code))"
        }
        if code == "agent_offline" { availability = .offline }
        if code == "agent_unavailable" { availability = .unavailable }
        let expiredPrompt = code == "start_expired" ? activeRun?.start.text : nil
        failRun(message, code: code, httpStatus: httpStatus)
        if let expiredPrompt { editConversation { $0.expiredPrompt = expiredPrompt } }
        if code == "model_unavailable" { reloadDirectory() }
    }

    private func failRun(_ message: String, code: String, httpStatus: Int? = nil) {
        guard let run = activeRun else { return }
        lastFailedRun = FailedRun(time: now(), runSuffix: String(run.start.runID.uuidString.suffix(4)),
            modelID: Self.diagnosticModelID(run.modelID), lastFrameType: run.lastFrameType,
            lastSequence: run.sequence, httpStatus: httpStatus, code: NativeAccountRavenError.safeCode(code))
        finish(error: message, restoreDraft: true)
    }

    // Only copy a catalog model identifier that fits the Cloud contract.
    private static func diagnosticModelID(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 200,
              value.range(of: #"^[a-z0-9][a-z0-9_.-]*(?:[/:][a-z0-9_.-]+){0,2}\z"#,
                          options: [.regularExpression, .caseInsensitive]) != nil,
              value.range(of: #"^(?:https?|file|ftp|ssh|wss?|mailto|accounts?|tenants?|workspaces?|projects?|organizations?)[/:]|(?:^|[/:])(?:sk[-_]|org[-_]|acct[-_]|proj[-_]|gh[pousr]_|github_pat_|AIza)"#,
                          options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        return value
    }

    private func reloadDirectory() {
        guard let client else { return }
        let generation = generation
        Task { [weak self] in await self?.refreshDirectory(client, generation: generation) }
    }

    private func finish(error: String? = nil, stopped: Bool = false, restoreDraft: Bool = false) {
        guard let run = activeRun else { return }
        activeRun = nil
        streamTask?.cancel()
        streamTask = nil
        cancelActions()
        let approvalPrefix = "approval:" + run.start.runID.uuidString + ":"
        editConversation {
            if restoreDraft, $0.draft.isEmpty { $0.draft = run.start.text }
            $0.error = error
            for index in $0.messages.indices {
                if $0.messages[index].id == run.replyMessageID {
                    $0.messages[index].kind = .reply(isStreaming: false)
                } else if $0.messages[index].id.hasPrefix(approvalPrefix),
                          case .approval(_, _, nil) = $0.messages[index].kind {
                    $0.messages[index].kind = .status
                    $0.messages[index].text = "Approval outcome unavailable."
                }
            }
            if stopped { $0.messages.append(.init(id: "stop:" + run.start.runID.uuidString, text: "Reply stopped.", kind: .status)) }
        }
    }

    func stop() {
        guard let run = activeRun, !run.stopping, let client else { return }
        if !run.attemptedStart {
            finish(stopped: true, restoreDraft: true)
            return
        }
        activeRun?.stopping = true
        submitStop(runID: run.start.runID, client: client)
    }

    private func submitStop(runID id: UUID, client: any NativeAccountRavenServing) {
        let generation = generation
        let wasAdmitted = activeRun?.admitted == true
        actionTasks["stop"] = Task { [weak self] in
            guard let self, self.currentRun(id, generation: generation) != nil else { return }
            do { try await client.stop(runID: id) }
            catch {
                guard let current = self.currentRun(id, generation: generation) else { return }
                if let status = self.authorizationFailure(error) { self.revokePresentation(status); return }
                if case .server(404, "run_not_found")? = error as? NativeAccountRavenError, !wasAdmitted {
                    self.actionTasks["stop"] = nil
                    if current.admitted { self.submitStop(runID: id, client: client) }
                    return
                }
                self.activeRun?.stopping = false
                self.editConversation { $0.error = "Cloud couldn't confirm Stop. Try again." }
            }
            if self.currentRun(id, generation: generation) != nil { self.actionTasks["stop"] = nil }
        }
    }

    func decide(approvalID: String, allow: Bool) {
        guard let run = activeRun, let client, run.pendingDecisions[approvalID] == nil,
              approvalIsPending(approvalID, runID: run.start.runID) else { return }
        activeRun?.pendingDecisions[approvalID] = allow
        submitDecision(approvalID, allow: allow, runID: run.start.runID, client: client)
    }

    private func approvalIsPending(_ approvalID: String, runID: UUID) -> Bool {
        guard let message = messages.first(where: { $0.id == approvalMessageID(approvalID, runID: runID) }),
              case .approval(_, let deadline, nil) = message.kind else { return false }
        return deadline > now()
    }

    private func submitDecision(_ approvalID: String, allow: Bool, runID id: UUID,
                                client: any NativeAccountRavenServing) {
        let key = approvalMessageID(approvalID, runID: id)
        let generation = generation
        actionTasks[key] = Task { [weak self] in
            guard let self, self.currentRun(id, generation: generation) != nil else { return }
            do {
                let winner = try await client.decide(runID: id, approvalID: approvalID, allow: allow)
                guard self.currentRun(id, generation: generation) != nil else { return }
                self.applyDecision(approvalID, allow: winner, runID: id)
            } catch {
                guard self.currentRun(id, generation: generation) != nil else { return }
                if let status = self.authorizationFailure(error) { self.revokePresentation(status); return }
                self.activeRun?.pendingDecisions.removeValue(forKey: approvalID)
                if self.approvalIsPending(approvalID, runID: id) {
                    self.editConversation { $0.error = "Cloud couldn't confirm the approval decision. Try again." }
                }
            }
            if self.currentRun(id, generation: generation) != nil { self.actionTasks[key] = nil }
        }
    }

    private func approvalMessageID(_ id: String, runID: UUID) -> String { "approval:" + runID.uuidString + ":" + id }

    private func applyDecision(_ id: String, allow: Bool, runID: UUID) {
        let key = approvalMessageID(id, runID: runID)
        activeRun?.pendingDecisions.removeValue(forKey: id)
        editConversation {
            guard let index = $0.messages.firstIndex(where: { $0.id == key }),
                  case .approval(_, let deadline, nil) = $0.messages[index].kind else { return }
            $0.messages[index].kind = .approval(id: id, deadline: deadline, result: allow)
        }
    }

    private func cancelActions() {
        actionTasks.values.forEach { $0.cancel() }
        actionTasks.removeAll()
    }
}

#if FUSION_VISUAL_QA_PROFILE
extension NativeAccountRavenController {
    enum PreviewMode { case online, offline, approval }

    func applyPreview(_ mode: PreviewMode) {
        let agent = NativeAccountRavenAgent(id: "synthetic-agent", name: "Raven",
            status: mode == .offline ? .offline : .online,
            models: [.init(id: "fixture-model", name: "Studio model", provider: "fixture")],
            defaultModelID: "fixture-model")
        availability = mode == .offline ? .offline : .online
        advertisesAccount = true
        agents = [agent]
        selectedAgentID = agent.id
        conversations = [agent.id: Conversation()]
        activeRun = nil
        guard mode == .approval else { return }
        let start = NativeAccountRavenStart(agentID: agent.id, runID: UUID(), chatID: UUID(),
            text: "Review the project's onboarding notes.", modelID: nil, sentAt: 1)
        activeRun = ActiveRun(start: start, agentName: agent.name, modelID: agent.defaultModelID, admitted: true)
        editConversation {
            $0.messages = [
                .init(id: "sample-user", text: start.text, kind: .user),
                .init(id: "sample-reply", text: "I found the setup checklist. May I open the linked project summary?", kind: .reply(isStreaming: false)),
                .init(id: approvalMessageID("fixture-approval", runID: start.runID),
                    text: "Open the project summary in Cloud", kind: .approval(id: "fixture-approval",
                        deadline: now().addingTimeInterval(150), result: nil)),
            ]
        }
    }
}
#endif
