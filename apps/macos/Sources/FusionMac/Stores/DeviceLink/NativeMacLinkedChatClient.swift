#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import Foundation
import Observation

/// Application state for one authenticated Mac link. The owner supplies a single
/// ordered writer and replaces this client when the account or pairing changes.
@MainActor @Observable final class NativeMacLinkedChatClient {
    enum Connection: Equatable { case offline, checking, online, unsupported, revoked }
    enum Failure: Error { case unavailable, runInProgress, chatUnavailable, approvalUnavailable, invalidReply, modelUnavailable, historyRequired }
    enum WriteFailure: Error {
        /// No frame was reserved or transmitted for this write.
        case notSubmitted
        /// The relay refused the exact staged Start before any delivery.
        case retryableStart
    }

    struct Approval: Codable {
        let id: String
        let summary: String
        let deadline: Int64
        var submitted = false
        var result: Bool?
    }

    struct Run: Codable {
        let id: String
        var threadID: String?
        let projectID: String?
        let linkedChatID: String
        let prompt: String
        let modelID: String?
        var createsProjectlessChat: Bool?
        var submittedDraft: SubmittedDraft?
        var startBody: String?
        var historyBaseline: UUID?
        var historyBaselineKnown: Bool?
        var seenApprovals: Set<String> = []
        var started = false
        var stopping = false
        var stopRetryAt: Int64?
        var reply = ""
        var finish: NativeDeviceLinkBody.FinishReason?
        var error: NativeDeviceLinkBody.ErrorCode?
        var approval: Approval?

        var isActive: Bool { finish == nil && error == nil }
    }

    enum DraftDestination: Codable, Hashable {
        case thread(String)
        case newChat(String?)
    }

    struct SubmittedDraft: Codable {
        let destination: DraftDestination
        let text: String
    }

    struct WithdrawnDraft: Codable {
        let threadID: String?
        let projectID: String?
        var text: String
    }

    struct Checkpoint: Codable {
        var activeRun: Run?
        var completedRuns: [Run] = []
        var withdrawnDraft: WithdrawnDraft?
    }

    var checkpoint: Checkpoint {
        .init(activeRun: activeRun, completedRuns: completedRuns, withdrawnDraft: withdrawnDraft)
    }

    struct LocalTurn: Identifiable {
        let run: Run
        let prompt: String?
        let reply: String?
        var id: String { run.id }
    }

    private struct Catalog {
        let request: String
        var host: String?
        var version: NativeLinkedCatalogMessage.Version?
        var nextPage = 0
        var projects: [NativeLinkedCatalogMessage.Project] = []
        var chats: [NativeLinkedCatalogMessage.Chat] = []
    }

    private(set) var connection = Connection.offline

    private var sharingWithdrawal: String?
    var sharingRefusal: String? {
        if connection == .revoked || !isAuthorized() { return "This Mac link has been closed." }
        if connection == .offline { return "The other Mac is offline or has stopped sharing." }
        return sharingWithdrawal
    }
    private(set) var computerName: String?
    private(set) var projects: [NativeLinkedCatalogMessage.Project] = []
    private(set) var chats: [NativeLinkedCatalogMessage.Chat] = []
    private(set) var models: [NativeDeviceLinkBody.Model] = []
    private(set) var selectedModelID: String?
    private(set) var defaultModelID: String?
    private(set) var selectedThread: String?
    private(set) var history: [NativeLinkedHistoryMessage.Entry] = []
    private(set) var olderHistory: String?
    private(set) var historyError: NativeLinkedHistoryMessage.Refusal?
    private(set) var activeRun: Run?
    private(set) var completedRuns: [Run] = []
    var withdrawnDraft: WithdrawnDraft?
    let actions: NativeMacRemoteActions
    var allowsRemoteWrites: Bool { actions.contains(.send) }
    private var composerDrafts: [DraftDestination: String] = [:]

    func draft(for destination: DraftDestination) -> String {
        guard allowsRemoteWrites, connection != .revoked, isAuthorized() else { return "" }
        return composerDrafts[destination] ?? ""
    }

    func setDraft(_ text: String, for destination: DraftDestination) {
        guard allowsRemoteWrites, connection != .revoked, isAuthorized() else { return }
        composerDrafts[destination] = text.isEmpty ? nil : text
    }

    @ObservationIgnored private let now: () -> Int64
    @ObservationIgnored private let isAuthorized: () -> Bool
    @ObservationIgnored private let startIsStaged: (String) -> Bool
    @ObservationIgnored private let stopIsStaged: (String) -> Bool
    @ObservationIgnored private let save: (Checkpoint) throws -> Void
    private var startWriteInProgress = false
    private struct ApprovalDecision: Equatable {
        let runID: String
        let approvalID: String
    }
    private var decidingApproval: ApprovalDecision?
    @ObservationIgnored private let write: (NativeDeviceLinkBody) async throws -> Void
    @ObservationIgnored private let writeStaged: (NativeDeviceLinkBody) async throws -> Void
    private var hostID: String?
    private var catalog: Catalog?
    private var version: NativeLinkedCatalogMessage.Version?
    private var catalogProbe: String?
    private var historyProbe: String?
    private var projectlessProbe: String?
    private var projectlessReady = false
    private var projectlessNewChatReady = false
    var canStartProjectlessChat: Bool {
        actions.contains(.newChat) && connection == .online && isAuthorized() && projectlessNewChatReady
    }
    private var modelRequest: String?
    private var modelsAreCurrent = false
    private var historyReady = false
    private var historyQuery: NativeLinkedHistoryMessage.Query?
    private var historyReadBefore: String?
    private var completedRunsAtHistoryHeadRequest: Set<String> = []
    private var historyDeadline: Int64?
    private var resumeEarlierHistory = false
    private var historyReplacing = false
    // The current host cursor follows this contiguous range. The display can
    // also retain older, previously loaded rows while the new cursor catches up.
    private var historyFrontier: [NativeLinkedHistoryMessage.Entry]?
    private var withholdsHistoryHead = false
    private var historyRefreshPending = false
    private var consumedHistoryCursors: Set<String> = []
    private var selectionEpoch = UUID()
    private var capabilityEpoch = UUID()

    init(now: @escaping () -> Int64, isAuthorized: @escaping () -> Bool, actions: NativeMacRemoteActions = .all,
         checkpoint: Checkpoint = .init(), save: @escaping (Checkpoint) throws -> Void = { _ in },
         startIsStaged: @escaping (String) -> Bool = { _ in false },
         stopIsStaged: @escaping (String) -> Bool = { _ in false },
         sendStaged: ((NativeDeviceLinkBody) async throws -> Void)? = nil,
         send: @escaping (NativeDeviceLinkBody) async throws -> Void) {
        self.now = now
        self.isAuthorized = isAuthorized
        self.actions = actions
        self.save = save
        self.startIsStaged = startIsStaged
        self.stopIsStaged = stopIsStaged
        write = send
        writeStaged = sendStaged ?? send
        restore(checkpoint)
    }

    func restore(_ checkpoint: Checkpoint) {
        guard allowsRemoteWrites else { return }
        activeRun = checkpoint.activeRun
        completedRuns = checkpoint.completedRuns
        withdrawnDraft = checkpoint.withdrawnDraft
        if let submission = activeRun?.submittedDraft, composerDrafts[submission.destination] == nil {
            composerDrafts[submission.destination] = submission.text
        }
    }

    func reconnected() async throws {
        try requireAuthorization()
        if connection != .offline { disconnected() }
        connection = .checking
        let probe = NativeDeviceLinkWire.catalogRequestPrefix + Self.id()
        catalogProbe = probe
        try await sendBody(.listProjects(requestId: probe))
    }

    func disconnected() {
        guard connection != .revoked else { return }
        connection = .offline
        capabilityEpoch = UUID()
        catalogProbe = nil
        catalog = nil
        historyProbe = nil
        historyReady = false
        projectlessProbe = nil
        projectlessReady = false
        projectlessNewChatReady = false
        modelRequest = nil
        modelsAreCurrent = false
        resumeEarlierHistory = resumeEarlierHistory || historyReadBefore != nil
        clearHistoryRequest()
        historyRefreshPending = false
        if let selectedChat, selectedChat.projectID == nil { clearHistory() }
        chats.removeAll { $0.projectID == nil }
        // A lost route does not settle the run or its unresolved approval.
    }

    func revoked() {
        disconnected()
        clearHistory()
        connection = .revoked
        hostID = nil
        version = nil
        computerName = nil
        projects = []
        chats = []
        models = []
        selectedModelID = nil
        defaultModelID = nil
        activeRun = nil
        completedRuns = []
        withdrawnDraft = nil
        composerDrafts.removeAll()
    }

    func open(_ thread: String) async throws {
        try requireOnline()
        guard chats.contains(where: { $0.threadID == thread }) else { throw Failure.chatUnavailable }
        sharingWithdrawal = nil
        if selectedThread == thread {
            if historyReady, historyQuery == nil {
                try await requestHistory(before: nil, replacing: !history.isEmpty)
            }
        } else {
            clearHistory()
            selectedThread = thread
            if historyReady { try await requestHistory(before: nil) }
        }
    }

    func readOlder() async throws {
        try requireOnline()
        guard historyQuery == nil, let olderHistory else { return }
        if historyReady { try await requestHistory(before: olderHistory) }
        else { resumeEarlierHistory = true }
    }

    func expireHistoryRead() {
        guard let historyDeadline, now() >= historyDeadline else { return }
        resumeEarlierHistory = resumeEarlierHistory || historyReadBefore != nil
        historyProbe = nil
        clearHistoryRequest()
        historyError = .notReady
    }

    func retryHistory() async throws {
        try requireOnline()
        guard selectedThread != nil, historyQuery == nil, historyProbe == nil else { return }
        if historyReady { try await requestHistory(before: nil, replacing: !history.isEmpty) }
        else { try await probeHistory() }
    }

    var isLoadingHistory: Bool {
        historyQuery != nil || (selectedThread != nil && historyProbe != nil)
    }

    /// A live local reply supersedes a saved partial reply for the same run.
    /// Everything else remains in authoritative server-history order.
    var historyForDisplay: [NativeLinkedHistoryMessage.Entry] {
        let turns = runs(for: selectedThread)
        let preferred = Set(turns.filter { localReplyTakesPriority($0, saved: history) }.map(\.id))
        return history.filter { entry in
            !(entry.role == .assistant && entry.runID.map(preferred.contains) == true)
        }
    }

    private func runs(for threadID: String?) -> [Run] {
        (completedRuns + (activeRun.map { [$0] } ?? [])).filter { $0.started && $0.threadID == threadID }
    }

    func localTurns(for threadID: String?) -> [LocalTurn] {
        let saved = selectedThread == threadID ? history : []
        let turns = runs(for: threadID)
        return turns.compactMap { run in
            let promptSaved = saved.contains { $0.runID == run.id && $0.role == .user }
            let prompt = promptSaved ? nil : run.prompt
            let reply = localReplyTakesPriority(run, saved: saved) ? run.reply : nil
            guard prompt != nil || reply != nil else { return nil }
            return .init(run: run, prompt: prompt, reply: reply)
        }
    }

    private func localReplyTakesPriority(_ run: Run, saved: [NativeLinkedHistoryMessage.Entry]) -> Bool {
        guard !run.reply.isEmpty else { return false }
        let replies = saved.filter { $0.runID == run.id && $0.role == .assistant }
        guard !replies.isEmpty else { return true }
        guard replies.count == 1, let entry = replies.first, let text = entry.text else { return false }
        if entry.moreBefore { return run.reply.hasSuffix(text) }
        return run.isActive && run.reply.hasPrefix(text)
    }

    private func overlapsUncorrelatedTurn(_ entries: [NativeLinkedHistoryMessage.Entry], hasOlder: Bool) -> Bool {
        runs(for: selectedThread).contains { run in
            guard completedRunsAtHistoryHeadRequest.contains(run.id), !run.reply.isEmpty,
                  !entries.contains(where: { $0.runID == run.id }) else { return false }
            let following: ArraySlice<NativeLinkedHistoryMessage.Entry>
            if let anchor = run.historyBaseline {
                guard let index = entries.firstIndex(where: { $0.id == anchor }) else { return false }
                following = entries.suffix(from: index + 1)
            } else {
                guard !hasOlder else { return false }
                following = entries[...]
            }
            return zip(following, following.dropFirst()).contains { user, reply in
                user.role == .user && reply.role == .assistant && user.runID == nil && reply.runID == nil &&
                    !user.moreBefore && !reply.moreBefore && user.text == run.prompt && reply.text == run.reply
            }
        }
    }

    var isRefreshingModels: Bool { modelRequest != nil }

    var connectionStatus: String {
        switch connection {
        case .offline: "Offline"
        case .checking: "Connecting"
        case .online: "Connected"
        case .unsupported: "Linked chats unavailable"
        case .revoked: "Unlinked"
        }
    }

    /// Nil deliberately uses the host's default model. Keep a missing selection
    /// visible after refresh; sending it requires the person to choose again.
    func selectModel(_ id: String?) throws {
        try requireRemoteWrites()
        try requireOnline()
        if let id {
            guard modelsAreCurrent, models.contains(where: { $0.id == id }) else { throw Failure.modelUnavailable }
        }
        selectedModelID = id
    }

    func refreshModels() async throws {
        try requireRemoteWrites()
        try requireOnline()
        let request = Self.id()
        modelRequest = request
        do { try await sendBody(.listModels(requestId: request)) }
        catch {
            if modelRequest == request { modelRequest = nil }
            throw error
        }
    }

    func sendDraft(to destination: DraftDestination) async throws {
        let original = draft(for: destination)
        let submitted = SubmittedDraft(destination: destination, text: original)
        let text = original.trimmingCharacters(in: .whitespacesAndNewlines)
        switch destination {
        case .newChat(let projectID):
            try await startNewChat(projectID: projectID, prompt: text, submittedDraft: submitted)
        case .thread(let threadID):
            try await send(text, to: threadID, submittedDraft: submitted)
        }
    }

    var canRetryStart: Bool {
        guard allowsRemoteWrites, !startWriteInProgress, connection != .revoked, isAuthorized(),
              let run = activeRun, run.isActive, !run.started, let body = run.startBody else { return false }
        return startIsStaged(body)
    }

    func retryStart() async throws {
        try requireRemoteWrites()
        try requireAuthorization()
        guard canRetryStart, let encoded = activeRun?.startBody else { throw Failure.runInProgress }
        let body = try NativeDeviceLinkBody.parse(NativeDeviceLinkWire.parseObject(Data(encoded.utf8)))
        try await transmitStart(body, stagedOnly: true)
    }

    func send(_ text: String, to target: String? = nil, submittedDraft: SubmittedDraft? = nil) async throws {
        try requireRemoteWrites()
        try requireOnline()
        if canRetryStart, let run = activeRun, run.threadID == selectedThread,
           target == nil || target == run.threadID, run.prompt == text {
            try await retryStart()
            return
        }
        guard activeRun?.isActive != true else { throw Failure.runInProgress }
        guard let chat = selectedChat, target == nil || chat.threadID == target else {
            throw Failure.chatUnavailable
        }
        try requireSelectedModel()
        let runID = Self.id()
        let chatID = chat.linkedChatID ?? chat.threadID
        let body: NativeDeviceLinkBody
        if let projectID = chat.projectID {
            guard let project = projects.first(where: { $0.projectID == projectID }) else { throw Failure.chatUnavailable }
            body = .startInChat(runId: runID, chatId: chatID, projectId: project.legacyProjectID,
                                threadId: chat.threadID, mode: .askForApproval, prompt: text, modelId: selectedModelID)
        } else {
            guard projectlessReady else { throw Failure.chatUnavailable }
            body = .startProjectless(runId: runID, chatId: chatID, threadId: chat.threadID,
                                     mode: .askForApproval, prompt: text, modelId: selectedModelID)
        }
        try await submit(body, run: .init(id: runID, threadID: chat.threadID, projectID: chat.projectID,
                                          linkedChatID: chatID, prompt: text, modelID: selectedModelID,
                                          submittedDraft: submittedDraft))
    }

    /// The host allocates the thread. The generated chat ID is only this link's
    /// correlation key and is rebound through the host's subsequent catalog.
    func startNewChat(projectID: String?, prompt: String, submittedDraft: SubmittedDraft? = nil) async throws {
        guard actions.contains(.newChat) else { throw Failure.unavailable }
        try requireOnline()
        guard activeRun?.isActive != true else { throw Failure.runInProgress }
        try requireSelectedModel()
        let runID = Self.id(), chatID = Self.id()
        let body: NativeDeviceLinkBody
        if let projectID {
            guard let project = projects.first(where: { $0.projectID == projectID }) else { throw Failure.chatUnavailable }
            body = .start(runId: runID, chatId: chatID, projectId: project.legacyProjectID,
                mode: .askForApproval, prompt: prompt, modelId: selectedModelID)
        } else {
            guard canStartProjectlessChat else { throw Failure.unavailable }
            body = .startProjectless(runId: runID, chatId: chatID, threadId: nil,
                mode: .askForApproval, prompt: prompt, modelId: selectedModelID)
        }
        _ = try body.json()
        let previousSelection = selectedThread
        let previousHistory = history, previousCursor = olderHistory, previousError = historyError
        let previousConsumed = consumedHistoryCursors
        let previousFrontier = historyFrontier
        let previouslyWithheldHead = withholdsHistoryHead
        var epoch: UUID?
        do {
            try await submit(body, run: .init(id: runID, threadID: nil, projectID: projectID,
                                              linkedChatID: chatID, prompt: prompt, modelID: selectedModelID,
                                              createsProjectlessChat: projectID == nil ? true : nil,
                                              submittedDraft: submittedDraft)) {
                self.clearHistory()
                epoch = self.selectionEpoch
            }
        } catch WriteFailure.notSubmitted {
            if selectionEpoch == epoch, connection == .online,
               let previousSelection, chats.contains(where: { $0.threadID == previousSelection }) {
                selectedThread = previousSelection
                history = previousHistory
                olderHistory = previousCursor
                historyError = previousError
                consumedHistoryCursors = previousConsumed
                historyFrontier = previousFrontier
                withholdsHistoryHead = previouslyWithheldHead
            }
            throw WriteFailure.notSubmitted
        }
    }

    private func requireSelectedModel() throws {
        if let selectedModelID {
            guard modelsAreCurrent, models.contains(where: { $0.id == selectedModelID }) else { throw Failure.modelUnavailable }
        }
    }

    private func submit(_ body: NativeDeviceLinkBody, run: Run, prepareSelection: (() -> Void)? = nil) async throws {
        let encoded = try body.json()
        let prior = checkpoint
        if let previous = prior.activeRun, previous.started, !previous.isActive, !historyCovers(previous) {
            // Keep local turns until the host supplies their saved messages.
            // Stop admitting more rather than silently evicting unsaved text.
            guard completedRuns.count < 32,
                  completedRuns.reduce(0, { $0 + $1.prompt.utf8.count + $1.reply.utf8.count }) +
                    previous.prompt.utf8.count + previous.reply.utf8.count <= 1_048_576 else { throw Failure.historyRequired }
            completedRuns.append(previous)
        }
        sharingWithdrawal = nil
        activeRun = run
        activeRun?.startBody = encoded
        activeRun?.historyBaseline = run.threadID == selectedThread ? history.last?.id : nil
        activeRun?.historyBaselineKnown = run.threadID == nil ||
            (run.threadID == selectedThread && (!history.isEmpty || (historyReady && historyQuery == nil && historyError == nil)))
        do { try save(checkpoint) }
        catch { restore(prior); throw error }
        prepareSelection?()
        do {
            try await transmitStart(body)
        } catch WriteFailure.notSubmitted {
            if activeRun?.id == run.id, activeRun?.started == false {
                try save(prior)
                restore(prior)
            }
            throw WriteFailure.notSubmitted
        }
    }

    private func transmitStart(_ body: NativeDeviceLinkBody, stagedOnly: Bool = false) async throws {
        startWriteInProgress = true
        defer { startWriteInProgress = false }
        if stagedOnly { try await writeStaged(body) }
        else { try await write(body) }
    }

    var canStop: Bool {
        guard actions.contains(.stop), connection != .revoked, isAuthorized(), !canRetryStart,
              let run = activeRun, run.isActive else { return false }
        if !run.stopping { return connection == .online }
        guard run.started, now() >= (run.stopRetryAt ?? 0) else { return false }
        return connection == .online || stopIsStaged(run.id)
    }

    func stop() async throws {
        guard actions.contains(.stop) else { throw Failure.unavailable }
        try requireAuthorization()
        guard canStop, let run = activeRun else {
            if sharingRefusal != nil { throw Failure.unavailable }
            return
        }
        let stagedOnly = connection != .online
        activeRun?.stopping = true
        activeRun?.stopRetryAt = now() + 10_000
        do {
            try save(checkpoint)
            let body = NativeDeviceLinkBody.stop(runId: run.id)
            if stagedOnly { try await writeStaged(body) }
            else { try await sendBody(body) }
        } catch WriteFailure.notSubmitted {
            if matches(run.id) {
                activeRun?.stopping = run.stopping
                activeRun?.stopRetryAt = run.stopRetryAt
                try save(checkpoint)
            }
            throw WriteFailure.notSubmitted
        }
    }

    func approvalHasExpired(_ approval: Approval) -> Bool { now() >= approval.deadline }

    func canDecide(approvalID: String?) -> Bool {
        guard actions.contains(.approve), connection == .online, isAuthorized(), let run = activeRun,
              run.isActive, run.started, !run.stopping, let approval = run.approval,
              approval.result == nil, !approval.submitted,
              approvalID == nil || approval.id == approvalID else { return false }
        return !approvalHasExpired(approval) &&
            decidingApproval != .init(runID: run.id, approvalID: approval.id)
    }

    func decide(allow: Bool, approvalID: String? = nil) async throws {
        guard actions.contains(.approve) else { throw Failure.unavailable }
        try requireOnline()
        guard canDecide(approvalID: approvalID), let run = activeRun,
              let approval = run.approval else { throw Failure.approvalUnavailable }
        // A failed preflight may still leave a prepared checkpoint on disk.
        // Leave it editable until the writer reserves the actual delivery.
        try save(checkpoint)
        let decision = ApprovalDecision(runID: run.id, approvalID: approval.id)
        decidingApproval = decision
        var mayHaveSubmitted = true
        defer {
            if decidingApproval == decision { decidingApproval = nil }
            if mayHaveSubmitted, matches(run.id), activeRun?.approval?.id == approval.id {
                activeRun?.approval?.submitted = true
            }
        }
        do {
            try await sendBody(.decision(runId: run.id, approvalId: approval.id, allow: allow))
        } catch WriteFailure.notSubmitted {
            mayHaveSubmitted = false
            throw WriteFailure.notSubmitted
        }
    }

    func receive(_ body: NativeDeviceLinkBody) async throws {
        guard connection != .offline, connection != .revoked else { return }
        guard isAuthorized() else { revoked(); return }
        let epoch = capabilityEpoch
        do { try await apply(body) }
        catch NativeMacPeerRecoveryFailure.interruptedSend, WriteFailure.notSubmitted {
            // A read triggered by an incoming update can race a lost route.
            // Rediscover on the next connection and keep any admitted run.
            if capabilityEpoch == epoch { disconnected() }
        }
    }

    private func apply(_ body: NativeDeviceLinkBody) async throws {
        if body.isMacRunEvent {
            if try applyRunEvent(body) { try await refreshCatalogAfterNewChat() }
            return
        }
        switch body {
        case .computerName(let name): computerName = name
        case .catalogOffer(let request, _, let features):
            try await receiveOffer(request: request, features: features)
        case .projects(let request, _, _):
            if request == catalogProbe {
                catalogProbe = nil
                connection = .unsupported
            } else if request == historyProbe {
                try await fallBackToBaseHistory(after: request)
            }
        case .catalog(let message): try await receiveCatalog(message)
        case .history(let message):
            try receiveHistory(message)
            try await resumeEarlierHistoryIfNeeded()
            try await refreshHistoryIfNeeded()
        case .models(let request, let offered, let defaultID) where request == modelRequest:
            guard Set(offered.map(\.id)).count == offered.count,
                  defaultID.map({ id in offered.contains { $0.id == id } }) ?? true else { throw Failure.invalidReply }
            modelRequest = nil
            models = offered
            defaultModelID = defaultID
            modelsAreCurrent = true
        default: break
        }
    }

    /// Reduce the received run event without suspending for catalog traffic.
    /// The caller can commit the result and retire the event together first.
    func applyRunEvent(_ body: NativeDeviceLinkBody) throws -> Bool {
        guard connection != .offline, connection != .revoked, isAuthorized() else { throw Failure.unavailable }
        guard allowsRemoteWrites else { return false }
        switch body {
        case .started(let id) where matches(id):
            if let draft = activeRun?.submittedDraft, self.draft(for: draft.destination) == draft.text {
                setDraft("", for: draft.destination)
            }
            activeRun?.submittedDraft = nil
            activeRun?.startBody = nil
            activeRun?.started = true
        case .reply(let id, let text) where matches(id) && activeRun?.started == true:
            activeRun?.reply += text
        case .approval(let id, let approvalID, let summary, let deadline) where matches(id):
            if let run = activeRun, run.started, !run.stopping, now() < deadline,
               !run.seenApprovals.contains(approvalID), run.projectID != nil {
                activeRun?.seenApprovals.insert(approvalID)
                activeRun?.approval = .init(id: approvalID, summary: summary, deadline: deadline)
            }
        case .approvalResult(let id, let approvalID, let allow) where activeRun?.id == id:
            if activeRun?.approval?.id == approvalID, activeRun?.approval?.result == nil {
                activeRun?.approval?.result = allow
            }
        case .finished(let id, let reason) where matches(id):
            activeRun?.finish = reason
            return activeRun?.started == true && activeRun?.threadID == nil
        case .error(let id, .deliveryUnconfirmed):
            if activeRun?.id == id {
                activeRun?.error = .deliveryUnconfirmed
            } else if let index = completedRuns.firstIndex(where: { $0.id == id }) {
                completedRuns[index].error = .deliveryUnconfirmed
            }
        case .error(let id, let code) where matches(id):
            guard let run = activeRun else { break }
            if code == .chatUnavailable || code == .projectUnavailable {
                withdrawTarget(of: run, entireProject: code == .projectUnavailable)
            } else {
                activeRun?.error = code
                if code == .deviceOff { sharingWithdrawal = "Sharing is off on the other Mac." }
            }
        default: break
        }
        return false
    }

    func refreshCatalogAfterNewChat() async throws {
        guard connection == .online, catalog == nil, isAuthorized() else { return }
        try await requestCatalog()
    }

    private func withdrawTarget(of run: Run, entireProject: Bool) {
        catalog = nil
        retireWithdrawnRun(run)
        if entireProject, let projectID = run.projectID {
            install(projects: projects.filter { $0.projectID != projectID }, chats: chats)
        } else if let threadID = run.threadID {
            install(projects: projects, chats: chats.filter { $0.threadID != threadID })
        }
    }

    private func retireWithdrawnRun(_ run: Run) {
        sharingWithdrawal = "The other Mac stopped sharing this chat."
        if !run.started {
            let threadID: String?
            if case .newChat? = run.submittedDraft?.destination { threadID = nil }
            else { threadID = run.threadID }
            withdrawnDraft = .init(threadID: threadID, projectID: run.projectID,
                                   text: run.submittedDraft?.text ?? run.prompt)
        }
        activeRun = nil
    }

    private var selectedChat: NativeLinkedCatalogMessage.Chat? {
        chats.first { $0.threadID == selectedThread }
    }

    private func matches(_ runID: String) -> Bool { activeRun?.id == runID && activeRun?.isActive == true }

    private func sendBody(_ body: NativeDeviceLinkBody) async throws {
        try requireAuthorization()
        _ = try body.json()
        try await write(body)
    }

    private func requireAuthorization() throws {
        guard connection != .revoked, isAuthorized() else {
            revoked()
            throw Failure.unavailable
        }
    }

    private func requireOnline() throws {
        try requireAuthorization()
        guard connection == .online else { throw Failure.unavailable }
    }

    private func requireRemoteWrites() throws {
        guard allowsRemoteWrites else { throw Failure.unavailable }
    }

    private func receiveOffer(request: String, features: [String]) async throws {
        if request == catalogProbe {
            catalogProbe = nil
            guard features.contains(NativeDeviceLinkWire.catalogFeature), features.contains("models") else {
                connection = .unsupported
                return
            }
            try await requestCatalog()
        } else if request == historyProbe {
            let origin = NativeDeviceLinkWire.isHistoryOriginRequest(request)
            let expected = origin ? ["models", "history-v1", "history-origin-v1"] : ["models", "history-v1"]
            guard Set(features) == Set(expected) else { try await fallBackToBaseHistory(after: request); return }
            historyProbe = nil
            historyDeadline = nil
            historyReady = true
            if selectedThread != nil { try await requestHistory(before: nil, replacing: !history.isEmpty) }
        } else if request == projectlessProbe {
            projectlessProbe = nil
            projectlessReady = features.contains(NativeDeviceLinkWire.projectlessFeature)
            projectlessNewChatReady = projectlessReady && features.contains(NativeDeviceLinkWire.newProjectlessChatFeature)
        }
    }

    private func requestCatalog() async throws {
        let request = Self.id()
        catalog = .init(request: request)
        try await sendBody(.catalog(.list(requestID: request, known: nil, page: 0)))
    }

    private func receiveCatalog(_ message: NativeLinkedCatalogMessage) async throws {
        switch message {
        case .page(let page):
            guard var catalog, catalog.request == page.requestID else { return }
            if page.page == 0, catalog.nextPage > 0 {
                // The host restarts at page zero when its prepared snapshot expires.
                catalog = .init(request: page.requestID)
            }
            guard catalog.nextPage == page.page else { return }
            guard (hostID ?? page.hostID) == page.hostID, (catalog.host ?? page.hostID) == page.hostID,
                  (catalog.version ?? page.version) == page.version else { throw Failure.invalidReply }
            if let version, page.version.epoch == version.epoch, page.version.revision < version.revision { return }
            catalog.projects.append(contentsOf: page.projects)
            catalog.chats.append(contentsOf: page.chats)
            if page.last {
                guard Set(catalog.projects.map(\.projectID)).count == catalog.projects.count,
                      Set(catalog.chats.map(\.threadID)).count == catalog.chats.count else { throw Failure.invalidReply }
                hostID = page.hostID
                version = page.version
                try installCatalog(projects: catalog.projects, chats: catalog.chats)
                self.catalog = nil
                let wasChecking = connection == .checking
                connection = .online
                if wasChecking { try await probeAfterCatalog() }
            } else {
                guard page.page < NativeLinkedCatalogMessage.maximumPage else { throw Failure.invalidReply }
                catalog.host = page.hostID
                catalog.version = page.version
                catalog.nextPage += 1
                self.catalog = catalog
                try await sendBody(.catalog(.list(requestID: page.requestID, known: page.version, page: catalog.nextPage)))
            }
        case .changed(let change):
            guard let version else { return }
            if version.epoch == change.epoch && change.revision <= version.revision { return }
            guard version.epoch == change.epoch, version.revision == change.from else {
                // There may have been a withdrawal in the missed part of the feed.
                connection = .checking
                // Withdraw visible content immediately, but a missed feed event
                // is not evidence that an uncertain start was never admitted.
                projects = []
                chats = []
                clearHistory()
                activeRun?.reply = ""
                activeRun?.approval = nil
                completedRuns = []
                try await requestCatalog()
                return
            }
            catalog = nil
            let previousSelected = selectedChat
            let replacedProjects = Set(change.projects.map(\.projectID) + change.removedProjects)
            let replacedChats = Set(change.chats.map(\.threadID) + change.removedChats)
            try installCatalog(projects: projects.filter { !replacedProjects.contains($0.projectID) } + change.projects,
                               chats: chats.filter { !replacedChats.contains($0.threadID) } + change.chats)
            self.version = .init(epoch: change.epoch, revision: change.revision)
            if !change.removedProjects.isEmpty, connection == .online {
                resumeEarlierHistory = resumeEarlierHistory || historyReadBefore != nil
                clearHistoryRequest()
                try await probeHistory()
            }
            if let selected = selectedChat, selected != previousSelected, selected.activity == .idle,
               activeRun?.threadID != selected.threadID || activeRun?.isActive != true {
                // Host-local runs have no linked live-reply feed. Their committed
                // messages are available through the existing catalog/history route.
                historyRefreshPending = true
                try await refreshHistoryIfNeeded()
            }
            if connection == .checking, catalogProbe == nil { try await requestCatalog() }
        case .refused(let request, _) where request == catalog?.request:
            catalog = nil
            connection = .unsupported
            install(projects: [], chats: [])
        default: break
        }
    }

    private func probeAfterCatalog() async throws {
        guard allowsRemoteWrites else { try await probeHistory(); return }
        let epoch = capabilityEpoch
        let projectless = NativeDeviceLinkWire.projectlessProbe + Self.id()
        let model = Self.id()
        projectlessProbe = projectless
        modelRequest = model
        try await probeHistory()
        guard connection == .online, capabilityEpoch == epoch else { return }
        try await sendBody(.listProjects(requestId: projectless))
        guard connection == .online, capabilityEpoch == epoch, modelRequest == model else { return }
        try await sendBody(.listModels(requestId: model))
    }

    private func probeHistory() async throws {
        historyReady = false
        historyError = nil
        let probe = NativeLinkedHistoryMessage.originDiscoveryPrefix + Self.id()
        historyProbe = probe
        historyDeadline = now() + 15_000
        try await sendBody(.listProjects(requestId: probe))
    }

    private func fallBackToBaseHistory(after probe: String) async throws {
        historyProbe = nil
        historyDeadline = nil
        if NativeDeviceLinkWire.isHistoryOriginRequest(probe) {
            let base = NativeLinkedHistoryMessage.discoveryPrefix + Self.id()
            historyProbe = base
            historyDeadline = now() + 15_000
            try await sendBody(.listProjects(requestId: base))
        } else {
            historyError = .notReady
        }
    }

    private func installCatalog(projects: [NativeLinkedCatalogMessage.Project],
                                chats: [NativeLinkedCatalogMessage.Chat]) throws {
        let wasWaitingForStart = activeRun?.started == false
        install(projects: projects, chats: chats)
        // Catalog events are not in the durable run inbox. Keep a withdrawn
        // draft before a late refusal or a restart can arrive.
        if wasWaitingForStart, activeRun == nil {
            try save(checkpoint)
        }
    }

    private func install(projects: [NativeLinkedCatalogMessage.Project], chats: [NativeLinkedCatalogMessage.Chat]) {
        let previouslySelected = selectedChat
        self.projects = projects
        let allowedProjects = Set(projects.map(\.projectID))
        self.chats = chats.filter { $0.projectID.map(allowedProjects.contains) ?? true }
        if let previouslySelected, selectedChat?.projectID != previouslySelected.projectID || selectedChat == nil {
            sharingWithdrawal = "The other Mac stopped sharing this chat."
            clearHistory()
        }
        completedRuns = completedRuns.compactMap { run in
            var retained = run
            if let thread = run.threadID {
                return self.chats.contains { $0.threadID == thread && $0.projectID == run.projectID } ? retained : nil
            }
            guard run.projectID.map(allowedProjects.contains) ?? (run.createsProjectlessChat == true) else { return nil }
            let matches = self.chats.filter { $0.projectID == run.projectID && $0.linkedChatID == run.linkedChatID }
            if matches.count == 1 { retained.threadID = matches.first?.threadID }
            return retained
        }
        if let run = activeRun {
            if let thread = run.threadID {
                if !self.chats.contains(where: { $0.threadID == thread && $0.projectID == run.projectID }) {
                    retireWithdrawnRun(run)
                }
            } else if run.projectID.map(allowedProjects.contains) ?? (run.createsProjectlessChat == true) {
                let matches = self.chats.filter { $0.projectID == run.projectID && $0.linkedChatID == run.linkedChatID }
                if matches.count == 1, let chat = matches.first {
                    activeRun?.threadID = chat.threadID
                    if selectedThread == nil {
                        clearHistory()
                        selectedThread = chat.threadID
                    }
                }
                // A catalog can precede the host's durable thread mapping. Keep
                // the run and its reply, including an uncertain start receipt.
            } else {
                retireWithdrawnRun(run)
            }
        }
    }

    private func clearHistory() {
        selectionEpoch = UUID()
        selectedThread = nil
        history = []
        historyFrontier = nil
        withholdsHistoryHead = false
        olderHistory = nil
        clearHistoryRequest()
        historyRefreshPending = false
        resumeEarlierHistory = false
        historyError = nil
        consumedHistoryCursors = []
    }

    private func clearHistoryRequest() {
        historyQuery = nil
        historyReadBefore = nil
        completedRunsAtHistoryHeadRequest = []
        historyReplacing = false
        if historyProbe == nil { historyDeadline = nil }
    }

    private func resumeEarlierHistoryIfNeeded() async throws {
        guard resumeEarlierHistory, historyReady, historyError == nil, historyQuery == nil, selectedChat != nil,
              connection == .online else { return }
        if let olderHistory { try await requestHistory(before: olderHistory) }
        else { resumeEarlierHistory = false }
    }

    private func refreshHistoryIfNeeded() async throws {
        guard historyRefreshPending, connection == .online, historyReady, historyQuery == nil, selectedChat != nil else { return }
        historyRefreshPending = false
        try await requestHistory(before: nil, replacing: true)
    }

    private func requestHistory(before: String?, replacing: Bool = false) async throws {
        try requireOnline()
        guard historyReady, let chat = selectedChat else { throw Failure.chatUnavailable }
        let query = NativeLinkedHistoryMessage.Query(requestID: Self.id(), projectID: chat.projectID, threadID: chat.threadID)
        historyQuery = query
        historyReadBefore = before
        if before == nil {
            completedRunsAtHistoryHeadRequest = Set(runs(for: chat.threadID).filter {
                $0.finish == .complete && $0.historyBaselineKnown == true
            }.map(\.id))
        }
        historyDeadline = now() + 15_000
        historyReplacing = replacing
        historyError = nil
        do { try await sendBody(.history(.read(query, before: before))) }
        catch {
            if historyQuery == query {
                clearHistoryRequest()
            }
            throw error
        }
    }

    private func receiveHistory(_ message: NativeLinkedHistoryMessage) throws {
        switch message {
        case .page(let query, var entries, let next):
            guard query == historyQuery, query.threadID == selectedThread else { return }
            let previouslyVisible = resumeEarlierHistory && historyReadBefore != nil ? Set(history.map(\.id)) : nil
            var consumed = historyReplacing ? [] : consumedHistoryCursors
            if !historyReplacing, let cursor = olderHistory { consumed.insert(cursor) }
            guard next.map({ !consumed.contains($0) }) ?? true else { throw Failure.invalidReply }
            var retained = historyReplacing ? [] : historyFrontier ?? history
            if let suffix = retained.first, suffix.moreBefore {
                guard let prefix = entries.popLast(), prefix.id == suffix.id, prefix.time == suffix.time,
                      prefix.role == suffix.role, prefix.runID == suffix.runID, prefix.hasAttachment == suffix.hasAttachment,
                      let leading = prefix.text, let trailing = suffix.text else { throw Failure.invalidReply }
                retained[0] = .init(id: suffix.id, role: suffix.role, time: suffix.time, text: leading + trailing,
                                    moreBefore: prefix.moreBefore, hasAttachment: suffix.hasAttachment, runID: suffix.runID)
            }
            let identifiers = entries.map(\.id) + retained.map(\.id)
            guard identifiers.count == Set(identifiers).count else { throw Failure.invalidReply }
            let contiguous = entries + retained
            if historyReadBefore == nil {
                withholdsHistoryHead = overlapsUncorrelatedTurn(entries, hasOlder: next != nil)
                if withholdsHistoryHead {
                    // Keep the server's new cursor and fragment boundary
                    // without putting its ambiguous turns on screen.
                    historyFrontier = next == nil ? nil : contiguous
                    olderHistory = next
                    consumedHistoryCursors = consumed
                    clearHistoryRequest()
                    return
                }
            }
            if withholdsHistoryHead {
                mergeEarlierWhileWithholdingHead(entries, frontier: retained)
                historyFrontier = next == nil ? nil : contiguous
            } else if next != nil, (historyReplacing || historyFrontier != nil), !contiguous.isEmpty {
                let ids = Set(contiguous.map(\.id))
                let known = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
                let preceding = history.prefix { !ids.contains($0.id) }
                let refreshed = contiguous.map { entry in
                    guard entry.moreBefore, let old = known[entry.id], old.role == entry.role,
                          old.time == entry.time, old.runID == entry.runID, old.hasAttachment == entry.hasAttachment,
                          let text = entry.text, let oldText = old.text, oldText.hasSuffix(text) else { return entry }
                    return old
                }
                history = Array(preceding) + refreshed
                historyFrontier = history == contiguous ? nil : contiguous
            } else {
                history = contiguous
                historyFrontier = nil
            }
            olderHistory = next
            consumedHistoryCursors = consumed
            clearHistoryRequest()
            if let previouslyVisible, entries.contains(where: { !previouslyVisible.contains($0.id) }) {
                resumeEarlierHistory = false
            }
            completedRuns = completedRuns.filter { !historyCovers($0) }
        case .refused(let query, let refusal) where query == historyQuery:
            resumeEarlierHistory = resumeEarlierHistory || historyReadBefore != nil
            clearHistoryRequest()
            historyError = refusal
            if refusal == .chatUnavailable {
                install(projects: projects, chats: chats.filter { $0.threadID != query.threadID })
                historyError = refusal
            }
        default: break
        }
    }

    private func mergeEarlierWhileWithholdingHead(_ earlier: [NativeLinkedHistoryMessage.Entry],
                                                frontier: [NativeLinkedHistoryMessage.Entry]) {
        var position = frontier.lazy.compactMap { boundary in self.history.firstIndex { $0.id == boundary.id } }.first
            ?? history.endIndex
        if let joined = frontier.first, let visible = history.firstIndex(where: { $0.id == joined.id }),
           history[visible].moreBefore, history[visible].role == joined.role, history[visible].time == joined.time,
           history[visible].runID == joined.runID, history[visible].hasAttachment == joined.hasAttachment,
           let suffix = history[visible].text, joined.text?.hasSuffix(suffix) == true {
            history[visible] = joined
        }
        for entry in earlier.reversed() {
            if let index = history.firstIndex(where: { $0.id == entry.id }) { position = index }
            else { history.insert(entry, at: position) }
        }
    }

    private func historyCovers(_ run: Run) -> Bool {
        guard run.threadID != nil, run.threadID == selectedThread else { return false }
        let promptSaved = history.contains { $0.runID == run.id && $0.role == .user && !$0.moreBefore }
        let replySaved = run.reply.isEmpty || history.contains { $0.runID == run.id && $0.role == .assistant && !$0.moreBefore }
        return promptSaved && replySaved
    }

    private static func id() -> String { UUID().uuidString.lowercased() }
}

extension NativeDeviceLinkBody {
    var macRunIdentifier: String? {
        switch self {
        case .start(let id, _, _, _, _, _), .startInChat(let id, _, _, _, _, _, _),
             .startProjectless(let id, _, _, _, _, _), .started(let id), .reply(let id, _),
             .finished(let id, _), .stop(let id), .approval(let id, _, _, _),
             .decision(let id, _, _), .approvalResult(let id, _, _), .error(let id, _):
            return id
        default:
            return nil
        }
    }

    var startsMacRun: Bool {
        switch self {
        case .start, .startInChat, .startProjectless: true
        default: false
        }
    }

    var isMacRunEvent: Bool {
        switch self {
        case .started, .reply, .approval, .approvalResult, .finished, .error: true
        default: false
        }
    }
}
#endif
