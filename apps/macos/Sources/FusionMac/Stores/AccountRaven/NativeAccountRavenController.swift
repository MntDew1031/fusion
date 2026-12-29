import AppKit
import CryptoKit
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
        var recoverableDraft: String?
    }

    private struct ThreadHistory {
        let chatID: UUID
        let generation: String
        var rows: [NativeAccountRavenThread.Message]
        var hasOlder: Bool
        var activeRunID: UUID?
        var activeRunWireID: String?
        var headSequence: Int

        init(_ page: NativeAccountRavenThread, rows: [NativeAccountRavenThread.Message]) {
            chatID = page.chatId
            generation = page.generation
            self.rows = rows
            hasOlder = page.hasOlder
            activeRunID = page.activeRunId
            activeRunWireID = page.activeRunWireID
            headSequence = page.headSequence
        }

        mutating func merge(_ page: NativeAccountRavenThread, rows incoming: [NativeAccountRavenThread.Message], older: Bool) {
            let wasEmpty = rows.isEmpty
            if !incoming.isEmpty {
                var bySequence = Dictionary(uniqueKeysWithValues: rows.map { ($0.sequence, $0) })
                for row in incoming { bySequence[row.sequence] = row }
                rows = bySequence.values.sorted { $0.sequence < $1.sequence }
            }
            if older || wasEmpty { hasOlder = page.hasOlder }
            if !older {
                activeRunID = page.activeRunId
                activeRunWireID = page.activeRunWireID
                headSequence = page.headSequence
            }
        }
    }

    private struct ActiveRun {
        let start: NativeAccountRavenStart
        let agentName: String
        let modelID: String?
        var files: [NativeRavenAttachmentTray.Item] = []
        var sequence = 0
        var lastFrameType: String?
        var admitted = false
        var confirmedInThread = false
        var attemptedStart = false
        var draftEditedAfterStart = false
        var stopping = false
        var stopAcknowledged = false
        var reconnecting = false
        var temporaryStatus: Int?
        var pendingDecisions: [String: Bool] = [:]

        var deadline: Date { Date(timeIntervalSince1970: Double(start.sentAt) / 1_000 + 12 * 60 + 30) }
        var userMessageID: String { "user:" + start.runID.uuidString }
        var replyMessageID: String { "reply:" + start.runID.uuidString }
    }

    private enum StartRefusal {
        case recognizedCode
        case confirmed(keepCurrentDraft: Bool)

        var restoresDraft: Bool {
            if case .confirmed(let keepCurrentDraft) = self { return !keepCurrentDraft }
            return true
        }
    }

    private(set) var ravenVisibilityEnabled: Bool
    private(set) var availability: Availability = .hidden
    private(set) var agents: [NativeAccountRavenAgent] = []
    private(set) var selectedAgentID: String?
    private(set) var advertisesAccount = false
    private(set) var lastFailedRun: FailedRun?
    private var conversations: [String: Conversation] = [:]
    private var activeRun: ActiveRun?
    private var stoppingSharedRunID: UUID?
    private var history: ThreadHistory?
    private var withdrawnReplies: Set<String> = []
    @ObservationIgnored private var pendingWithdrawalRecords: [NativeAccountKey: Set<String>] = [:]
    @ObservationIgnored private let withdrawalRecords = NativeRavenWithdrawalRecords()
    private var sharedConversation = Conversation()
    private var usesLegacyThread = false
    private var needsLatestPage = false
    /// Set when a run ends. Until a read that began afterwards finishes, the old conversation and the old
    /// review still match each other, and a message sent from them would be refused.
    private var unreadRunEnd: UUID?
    private(set) var isLoadingOlder = false
    private(set) var isClearingThread = false
    private(set) var isThreadFull = false
    private(set) var historyError: String?
    /// Files beside the draft. They stay with the conversation, not with one window.
    let tray = NativeRavenAttachmentTray()
    private(set) var attachmentsOffered = false
    private(set) var sentFiles: [String: [NativeAccountRavenAttachment]] = [:]
    private(set) var omittedFiles: (messageID: String, files: NativeAccountRavenOmittedFiles)?
    private(set) var previews: [String: CGImage] = [:]
    private(set) var openedFile: NativeAccountRavenOpenedFile?
    private(set) var openingFileID: String?
    @ObservationIgnored private var failedPreviews: Set<String> = []
    @ObservationIgnored private var previewQueue: [NativeAccountRavenAttachment] = []
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var quitObserver: NSObjectProtocol?
    private(set) var privacyReview: NativeAccountRavenPrivacyReview?
    private var lastSelectedRoute: NativeAccountRavenPrivacyRoute?
    private(set) var routeRequiresSelection = false
    private(set) var privacyChoices = NativeAccountRavenPrivacyChoices()
    private var legacyRetryAt: Date?

    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    private var scope: NativeCredentialKey?
    private var cloudNoticeDismissed = false
    @ObservationIgnored private let noticeDefaults: UserDefaults
    @ObservationIgnored private var grantID: UUID?
    @ObservationIgnored private var bindingHasClient = false
    @ObservationIgnored private var bindingSupportsPrivacy = false
    @ObservationIgnored private var client: (any NativeAccountRavenServing)?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var directoryRequest = UUID()
    @ObservationIgnored private var directoryTask: Task<Void, Never>?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var deadlineTask: Task<Void, Never>?
    @ObservationIgnored private var threadTask: Task<Void, Never>?
    @ObservationIgnored private var threadRequest = UUID()
    @ObservationIgnored private var threadRefreshPending = false
    @ObservationIgnored private var actionTasks: [String: Task<Void, Never>] = [:]

    init(ravenVisibilityEnabled: Bool = false, noticeDefaults: UserDefaults = .standard,
         now: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.ravenVisibilityEnabled = ravenVisibilityEnabled
        self.noticeDefaults = noticeDefaults
        self.now = now
        self.sleep = sleep
        tray.upload = { [weak self] id, name, data, progress in
            guard let self else { throw CancellationError() }
            return try await self.uploadFile(id: id, name: name, data: data, progress: progress)
        }
        tray.discard = { [weak self] in self?.discardUpload($0) }
        tray.allowsPictures = { [weak self] in self?.readsPictures == true }
        quitObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.endFileWork()
                NativeRavenAttachmentFolder.removeOwn()
            }
        }
    }

    deinit { if let quitObserver { NotificationCenter.default.removeObserver(quitObserver) } }

    var shouldShowInSidebar: Bool {
        ravenVisibilityEnabled && (!agents.isEmpty || (history?.headSequence ?? 0) > 0 || history?.activeRunID != nil)
    }
    func offersAccountChat(pairedRavenIsLinked: Bool, hasCachedIdentity: Bool) -> Bool {
        guard ravenVisibilityEnabled else { return false }
        if shouldShowInSidebar { return true }
        guard !pairedRavenIsLinked, hasCachedIdentity else { return false }
        return [.hidden, .checking, .unreachable].contains(availability)
    }
    func presentationMatches(_ current: NativeCredentialKey?) -> Bool { scope == current }
    var agentChoices: [NativeRavenAgentChoice] { agents.map { .init(id: $0.id, name: $0.name) } }
    var statusText: String {
        if activeRun?.stopping == true || stoppingSharedRunID != nil { return "Stopping" }
        if hasSharedRun { return "Raven is replying in this conversation." }
        if isReconnecting { return "Reconnecting…" }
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
        if let id = selectedAgent?.defaultModelID, selectedAgent?.localityByModelID[id] == "local" {
            return models.first { $0.id == id }
        }
        return nil
    }
    var modelSelectionLabel: String {
        if routeRequiresSelection || (currentConversation?.explicitModelID != nil && selectedModel == nil) {
            return "Review model"
        }
        return selectedModel?.name ?? "Choose a model"
    }
    var canResetModelSelection: Bool { (currentConversation?.explicitModelID != nil || routeRequiresSelection) && !isRunActive }
    var messages: [NativeRavenController.Message] {
        let overlay = (currentConversation?.messages ?? []).filter {
            if case .approval(_, _, let result) = $0.kind { return result != nil || hasApprovalAuthority }
            return true
        }
        guard history != nil, !usesLegacyThread else { return overlay }
        let committed = historyRows.map {
            NativeRavenController.Message(id: Self.messageID($0), text: $0.text,
                kind: $0.role == .user ? .user : .reply(isStreaming: false))
        }
        let committedIDs = Set(committed.map(\.id))
        return committed + overlay.filter { !committedIDs.contains($0.id) }
    }

    var isCheckingThread: Bool { !usesLegacyThread && history == nil && historyError == nil }
    var showsLegacyChat: Bool { usesLegacyThread }
    var transcriptGeneration: String? { history?.generation }
    var hasOlderMessages: Bool { !usesLegacyThread && history?.hasOlder == true }
    var canClearThread: Bool { history != nil && !usesLegacyThread && !needsLatestPage && !isClearingThread }
    var isReconnecting: Bool { activeRun?.reconnecting == true }
    var connectionNotice: String? { activeRun?.temporaryStatus == 429 ? Self.cloudBusyMessage : nil }
    var hasSharedRun: Bool { activeRun == nil && !usesLegacyThread && history?.activeRunID != nil }
    var recoverableDraft: String? { currentConversation?.recoverableDraft }

    var historyRows: [NativeAccountRavenThread.Message] {
        guard !usesLegacyThread, let history else { return [] }
        return history.rows.filter { !isWithdrawnReply($0, chatID: history.chatID, generation: history.generation) }
    }

    var selectedRoute: NativeAccountRavenPrivacyRoute? {
        guard let selectedAgentID, let selectedModel else { return nil }
        return privacyReview?.agents.first { $0.id == selectedAgentID }?.models.first { $0.id == selectedModel.id }
    }

    var selectedRecipient: String? { selectedModel.map(modelProviderLabel) }
    var showsCloudNotice: Bool {
        guard scope != nil, selectedRecipient != nil else { return false }
        return isExternalRecipient || (!cloudNoticeDismissed && !cloudNoticeSavedForCurrentAccount)
    }
    var cloudNoticeSavedForCurrentAccount: Bool {
        guard let account = scope?.account else { return false }
        return noticeDefaults.bool(forKey: Self.cloudNoticeKey(account))
    }
    func dismissCloudNotice() { cloudNoticeDismissed = true }
    func neverShowCloudNotice() {
        guard let account = scope?.account else { return }
        noticeDefaults.set(true, forKey: Self.cloudNoticeKey(account))
        cloudNoticeDismissed = true
    }
    private static func cloudNoticeKey(_ account: NativeAccountKey) -> String {
        let encoded = Data("\(account.issuer.rawValue)\0\(account.ownerId)".utf8).base64EncodedString()
        return "fusion.native.ravenCloudNoticeDismissed.v1.\(encoded)"
    }
    var isExternalRecipient: Bool {
        guard let selectedModel else { return false }
        return selectedAgent?.localityByModelID[selectedModel.id] == "remote"
    }
    var accountAllowsSyncedContext: Bool { privacyReview?.context.enabled == true }
    var privacyNotice: String? {
        guard client != nil, isPeerOnline, !isRunActive else { return nil }
        if !bindingSupportsPrivacy || usesLegacyThread {
            return "This Cloud connection needs Raven privacy support before you can send."
        }
        if routeRequiresSelection { return "The model's route changed. Choose the model again to review its destination." }
        if privacyReview == nil { return "Cloud couldn't verify what this message can share yet." }
        if selectedModel != nil && (unreadRunEnd != nil || !hasCurrentPrivacyReview) { return "Syncing the conversation before you can send." }
        return nil
    }
    private var hasCurrentPrivacyReview: Bool {
        guard let history, let review = privacyReview, !usesLegacyThread else { return false }
        return review.thread.chatId == history.chatID && review.thread.generation == history.generation &&
            review.thread.headSequence == history.headSequence &&
            review.thread.headSequence == (history.rows.last?.sequence ?? 0) &&
            zip(history.rows, history.rows.dropFirst()).allSatisfy { first, next in next.sequence - first.sequence == 1 }
    }

    func modelProviderLabel(_ model: NativeDeviceLinkBody.Model) -> String {
        Self.localityLabel(selectedAgent?.localityByModelID[model.id], provider: model.provider)
    }

    func replyModelLabel(_ id: String) -> String? {
        if let run = activeRun, id == run.replyMessageID, let route = run.start.privacyReview?.route {
            return "\(route.label) · \(Self.localityLabel(route.locality.rawValue, provider: route.provider))"
        }
        guard let model = history?.rows.first(where: { Self.messageID($0) == id })?.model else { return nil }
        return "\(model.label) · \(Self.localityLabel(model.locality, provider: model.provider))"
    }

    private static func localityLabel(_ locality: String?, provider: String) -> String {
        switch locality {
        case "local": "Your server"
        case "remote": "Third-party · \(provider)"
        default: provider
        }
    }

    static func messageID(_ row: NativeAccountRavenThread.Message) -> String {
        (row.role == .user ? "user:" : "reply:") + row.runId.uuidString
    }
    var chatError: String? { currentConversation?.error }
    var lastStartExpiredPrompt: String? {
        guard let prompt = currentConversation?.expiredPrompt, prompt.utf8.elementsEqual(draft.utf8) else { return nil }
        return prompt
    }
    var isLinked: Bool { selectedAgentID != nil && availability != .signedOut && availability != .revoked }
    var isPeerOnline: Bool { availability == .online }
    var isRunActive: Bool { activeRun != nil || hasSharedRun }
    var decisionsSent: Set<String> { Set(activeRun?.pendingDecisions.keys.map { $0 } ?? []) }
    var isThinking: Bool {
        guard let activeRun, !hasPendingApproval else { return false }
        return !messages.contains { $0.id == activeRun.replyMessageID && !$0.text.isEmpty }
    }
    var hasPendingApproval: Bool {
        guard hasApprovalAuthority else { return false }
        return messages.contains {
            if case .approval(_, _, nil) = $0.kind { return true }
            return false
        }
    }
    private var hasApprovalAuthority: Bool {
        guard let scope = activeRun?.start.privacyReview?.review.sessionScope else { return false }
        return privacyReview?.sessionScope == scope
    }
    var canSend: Bool {
        ravenVisibilityEnabled && client != nil && isPeerOnline && !isRunActive && !isClearingThread &&
            !needsLatestPage && unreadRunEnd == nil && !isThreadFull && !routeRequiresSelection &&
            hasCurrentPrivacyReview && selectedRoute != nil
    }

    var draft: String {
        get { currentConversation?.draft ?? "" }
        set {
            if !draft.utf8.elementsEqual(newValue.utf8) {
                privacyChoices = .init()
                activeRun?.draftEditedAfterStart = true
            }
            editConversation { $0.draft = newValue }
        }
    }

    private var currentConversation: Conversation? {
        if !usesLegacyThread { return sharedConversation }
        return selectedAgentID.flatMap { conversations[$0] }
    }

    private func editConversation(_ edit: (inout Conversation) -> Void) {
        if !usesLegacyThread {
            edit(&sharedConversation)
            return
        }
        guard let selectedAgentID, conversations[selectedAgentID] != nil else { return }
        edit(&conversations[selectedAgentID, default: Conversation()])
    }

    func bind(scope: NativeCredentialKey?, grantID: UUID?, client: (any NativeAccountRavenServing)?) {
        let supportsPrivacy = client?.supportsPrivacy == true
        guard self.scope != scope || self.grantID != grantID || bindingHasClient != (client != nil) ||
                bindingSupportsPrivacy != supportsPrivacy else { return }
        let wasAvailable = availability != .hidden
        let preserve = self.scope == scope && scope != nil && bindingHasClient && client != nil
        generation = UUID()
        pauseDirectoryReads()
        streamTask?.cancel()
        deadlineTask?.cancel()
        cancelThreadRequest()
        cancelActions()
        if self.scope != scope { cloudNoticeDismissed = false }
        if self.scope?.account != scope?.account {
            withdrawnReplies = []
        }
        self.scope = scope
        self.grantID = grantID
        self.client = client
        bindingHasClient = client != nil
        bindingSupportsPrivacy = supportsPrivacy
        privacyReview = nil
        privacyChoices = .init()
        advertisesAccount = client != nil
        if !preserve {
            endFileWork()
            lastFailedRun = nil
            activeRun = nil
            resetThreadState()
            conversations = [:]
            agents = []
            selectedAgentID = nil
        }
        guard let client, scope != nil else {
            availability = scope == nil && wasAvailable ? .signedOut : .hidden
            return
        }

        if !preserve { availability = .checking }
        startBackgroundReads()
        if let run = activeRun {
            let id = run.start.runID
            activeRun?.pendingDecisions.removeAll()
            startStream(runID: id, initial: nil)
            if run.stopping { submitStop(runID: id, client: client) }
        }
    }

    func setRavenVisibilityEnabled(_ enabled: Bool) {
        guard enabled != ravenVisibilityEnabled else { return }
        ravenVisibilityEnabled = enabled
        if enabled {
            startBackgroundReads()
        } else {
            pauseDirectoryReads()
            pausePreviewReads()
            if !isClearingThread, activeRun?.stopAcknowledged != true, stoppingSharedRunID == nil {
                cancelThreadRequest()
            }
        }
    }

    private func startBackgroundReads() {
        guard ravenVisibilityEnabled, let client, directoryTask == nil else { return }
        refreshThread()
        let generation = generation
        let sleep = sleep
        directoryTask = Task { [weak self] in
            while self?.canReadDirectory(generation) == true {
                await self?.refreshDirectory(client, generation: generation)
                self?.recoverThread()
                guard self?.canReadDirectory(generation) == true else { return }
                do { try await sleep(.seconds(12)) } catch { return }
            }
        }
    }

    private func pauseDirectoryReads() {
        directoryRequest = UUID()
        directoryTask?.cancel()
        directoryTask = nil
    }

    private func canReadDirectory(_ generation: UUID) -> Bool {
        ravenVisibilityEnabled && isCurrent(generation)
    }

    private func isCurrent(_ generation: UUID) -> Bool {
        self.generation == generation && client != nil && !Task.isCancelled
    }

    private func refreshDirectory(_ client: any NativeAccountRavenServing, generation: UUID) async {
        guard canReadDirectory(generation) else { return }
        let request = UUID()
        directoryRequest = request
        do {
            let review = client.supportsPrivacy ? try await client.privacy() : nil
            let discovered: [NativeAccountRavenAgent]
            if let review { discovered = review.catalog }
            else { discovered = try await client.agents() }
            guard canReadDirectory(generation), directoryRequest == request else { return }
            let previousReview = privacyReview
            privacyReview = review
            agents = discovered
            if selectedAgentID == nil, let first = discovered.first(where: { $0.status == .online }) ?? discovered.first {
                selectAgent(first.id)
            }
            if let selectedAgent {
                availability = selectedAgent.status == .online ? .online : .offline
            } else {
                availability = selectedAgentID == nil ? .noAgent : .unavailable
            }
            if previousReview?.thread != review?.thread || previousReview?.context != review?.context ||
                previousReview?.sessionScope != review?.sessionScope || lastSelectedRoute != selectedRoute {
                privacyChoices = .init()
            }
            if let previous = lastSelectedRoute, let next = selectedRoute,
               previous.id != next.id || previous.agentID != next.agentID ||
                previous.destinationId != next.destinationId || previous.routeRevision != next.routeRevision ||
                previous.locality != next.locality {
                routeRequiresSelection = true
            }
            if let selectedRoute { lastSelectedRoute = selectedRoute }
            updateAttachmentOffer()
            if activeRun != nil && (availability == .unavailable || (!isPeerOnline && usesLegacyThread)) {
                handleRunError(availability == .offline ? "agent_offline" : "agent_unavailable")
            }
        } catch {
            guard canReadDirectory(generation), directoryRequest == request else { return }
            privacyReview = nil
            privacyChoices = .init()
            if let status = authorizationFailure(error) {
                revokeForFailure(status)
            } else if Self.isRateLimited(error) {
                historyError = Self.cloudBusyMessage
                if selectedAgent == nil { availability = .unreachable }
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
        pauseDirectoryReads()
        streamTask?.cancel()
        deadlineTask?.cancel()
        cancelThreadRequest()
        cancelActions()
        client = nil
        endFileWork()
        lastFailedRun = nil
        activeRun = nil
        resetThreadState()
        conversations = [:]
        agents = []
        selectedAgentID = nil
        availability = status
    }

    func selectAgent(_ id: String) {
        guard activeRun == nil, let agent = agents.first(where: { $0.id == id }) else { return }
        guard selectedAgentID != id else { return }
        selectedAgentID = id
        if conversations[id] == nil {
            conversations[id] = usesLegacyThread && conversations.isEmpty
                ? Conversation(draft: sharedConversation.draft, explicitModelID: sharedConversation.explicitModelID,
                               recoverableDraft: sharedConversation.recoverableDraft)
                : Conversation()
        }
        reviewSelectedRoute()
        availability = agent.status == .online ? .online : .offline
    }

    func selectModel(_ id: String) {
        guard !isRunActive, models.contains(where: { $0.id == id }) else { return }
        guard routeRequiresSelection || currentConversation?.explicitModelID != id else { return }
        editConversation { $0.explicitModelID = id }
        reviewSelectedRoute()
    }

    func resetModelSelection() {
        guard canResetModelSelection else { return }
        editConversation { $0.explicitModelID = nil }
        reviewSelectedRoute()
    }

    func startNewChat() {
        guard usesLegacyThread, !isRunActive, let selectedAgentID else { return }
        let model = currentConversation?.explicitModelID
        conversations[selectedAgentID] = Conversation(explicitModelID: model)
    }

    private func reviewSelectedRoute() {
        privacyChoices = .init()
        routeRequiresSelection = false
        lastSelectedRoute = selectedRoute
        updateAttachmentOffer()
    }

    /// A failed refresh leaves the last answer in place, so the + button does not blink.
    private func updateAttachmentOffer() {
        guard let privacyReview else { return }
        attachmentsOffered = !usesLegacyThread &&
            privacyReview.agents.first { $0.id == selectedAgentID }?.acceptsAttachments == true
    }

    func resetPrivacyChoices() { privacyChoices = .init() }

    func choosePrivacy(_ choice: WritableKeyPath<NativeAccountRavenPrivacyChoices, Bool>, include: Bool) {
        guard canSend, isExternalRecipient, choice != \.syncedContext || accountAllowsSyncedContext else { return }
        privacyChoices[keyPath: choice] = include
        let allowed = Set(earlierFiles.filter { obstacle($0) == nil }.map(\.id))
        privacyChoices.earlierFiles.removeAll { !allowed.contains($0) }
    }

    func chooseEarlierFile(_ file: NativeAccountRavenEarlierFile, include: Bool) {
        guard canSend, isExternalRecipient else { return }
        if !include { privacyChoices.earlierFiles.removeAll { $0 == file.id } }
        else if !privacyChoices.earlierFiles.contains(file.id), obstacle(file) == nil {
            privacyChoices.earlierFiles.append(file.id)
        }
    }

    // MARK: Files

    /// What an upload belongs to. Cloud checks all of it.
    var uploadTarget: (agent: String, model: String, chat: UUID, generation: String)? {
        guard client != nil, attachmentsOffered, let agent = selectedAgentID, let route = selectedRoute,
              let history, !usesLegacyThread, !needsLatestPage else { return nil }
        return (agent, route.id, history.chatID, history.generation)
    }

    private func uploadFile(id: String, name: String, data: Data,
                            progress: @escaping @Sendable (Double) -> Void) async throws -> NativeAccountRavenAttachment {
        var renewals = 0
        while true {
            guard let client, let target = uploadTarget else {
                throw NativeAccountRavenError.server(status: 409, code: "attachments_unavailable")
            }
            let binding = generation
            do {
                return try await client.upload(.init(agentId: target.agent, modelId: target.model,
                    chatId: target.chat.uuidString.lowercased(), threadGeneration: target.generation,
                    uploadId: id, name: name), data: data, progress: progress)
            } catch {
                try Task.checkCancellation()
                if binding == generation, let status = authorizationFailure(error) {
                    revokeForFailure(status)
                    throw CancellationError()
                }
                // A renewed sign-in closes the old connection. Send the same upload again on the new one.
                guard error is CancellationError || binding != generation, renewals < 3 else { throw error }
                renewals += 1
                for _ in 0..<20 where binding == generation || uploadTarget == nil { try await sleep(.milliseconds(250)) }
                guard binding != generation else { throw error }
            }
        }
    }

    private func discardUpload(_ attachment: NativeAccountRavenAttachment) {
        guard let client, let thread = history?.generation else { return }
        // Cloud deletes an unsent file by itself later, so a failure here needs no message.
        Task { try? await client.removeUpload(attachment.id, generation: thread) }
    }

    /// Loads a saved picture's preview, one at a time.
    func loadPreview(_ attachment: NativeAccountRavenAttachment) {
        guard ravenVisibilityEnabled, attachment.isPicture, !attachment.isUnavailable, previews[attachment.id] == nil,
              !failedPreviews.contains(attachment.id), !previewQueue.contains(attachment) else { return }
        previewQueue.append(attachment)
        guard previewTask == nil else { return }
        previewTask = Task { [weak self] in
            while !Task.isCancelled, self?.ravenVisibilityEnabled == true, let next = self?.previewQueue.first {
                let image: CGImage?
                if let client = self?.client, let data = try? await client.download(next) {
                    image = await Task.detached { NativeRavenAttachmentPreparation.image(from: data, longest: 480) }.value
                } else { image = nil }
                guard !Task.isCancelled, let self else { return }
                if let image { self.previews[next.id] = image } else { self.failedPreviews.insert(next.id) }
                self.previewQueue.removeAll { $0 == next }
            }
            if !Task.isCancelled { self?.previewTask = nil }
        }
    }

    /// Opens a saved file inside Fusion once its bytes match. Nothing is written to disk or handed to another app.
    func openFile(_ attachment: NativeAccountRavenAttachment) {
        guard ravenVisibilityEnabled, let client, !attachment.isUnavailable, openingFileID == nil else { return }
        let generation = generation
        openingFileID = attachment.id
        openTask = Task { [weak self] in
            var opened: NativeAccountRavenOpenedFile?
            var failure: Error?
            do {
                let data = try await client.download(attachment)
                opened = await Task.detached { NativeAccountRavenOpenedFile.read(attachment, data: data) }.value
            } catch { failure = error }
            guard !Task.isCancelled, let self else { return }
            self.openingFileID = nil
            if let opened { self.openedFile = opened }
            else if generation == self.generation, let failure, let status = self.authorizationFailure(failure) {
                self.revokeForFailure(status)
            } else {
                self.editConversation { $0.error = "Couldn't open \(attachment.name). Try again." }
            }
        }
    }

    func closeOpenedFile() { openedFile = nil }

    /// Ends every transfer and drops every copy: signing out, another account or server, and quitting.
    func endFileWork() {
        tray.removeAll()
        attachmentsOffered = false
        endSavedFileWork()
    }

    private func pausePreviewReads() {
        previewTask?.cancel()
        previewTask = nil
        previewQueue = []
    }

    private func endSavedFileWork() {
        pausePreviewReads()
        openTask?.cancel()
        openTask = nil
        failedPreviews = []
        previews = [:]
        sentFiles = [:]
        omittedFiles = nil
        openedFile = nil
        openingFileID = nil
    }

    private func noteOmitted(_ files: NativeAccountRavenOmittedFiles, runID: UUID) {
        guard let run = activeRun, run.start.runID == runID else { return }
        omittedFiles = (run.replyMessageID, files)
    }

    func dismissChatError() { editConversation { $0.error = nil } }
    func dismissHistoryError() { historyError = nil }

    func restoreSubmittedDraft() {
        guard draft.isEmpty, let recoverableDraft else { return }
        privacyChoices = .init()
        editConversation {
            $0.draft = recoverableDraft
            $0.recoverableDraft = nil
        }
    }
    func sendDraft() { send(draft) }
    func retryExpiredPrompt() {
        if let lastStartExpiredPrompt { send(lastStartExpiredPrompt) }
    }

    private func send(_ text: String) {
        guard canSend, let agent = selectedAgent, let review = privacyReview, let route = selectedRoute else { return }
        guard canSendDraft else { return }
        let isBlank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !isBlank || !tray.isEmpty else { return }
        guard text.utf8.count <= 16_384 else {
            editConversation { $0.error = "This message is too long for Raven." }
            return
        }
        var choices = route.locality == .local
            ? NativeAccountRavenPrivacyChoices(syncedContext: review.context.enabled) : privacyChoices
        let allowed = Set(earlierFiles.filter { obstacle($0) == nil }.map(\.id))
        choices.earlierFiles.removeAll { !allowed.contains($0) }
        let files = tray.take()
        let start = NativeAccountRavenStart(agentID: agent.id, runID: UUID(), chatID: review.thread.chatId,
            text: isBlank ? "" : text, modelID: route.id, sentAt: Int64(now().timeIntervalSince1970 * 1_000),
            threadGeneration: review.thread.generation,
            privacyReview: .init(review: review, route: route, choices: choices),
            attachmentIDs: files.compactMap(\.attachment?.id))
        privacyChoices = .init()
        editConversation {
            $0.error = nil
            $0.expiredPrompt = nil
            if $0.draft == text { $0.draft = "" }
        }
        activeRun = ActiveRun(start: start, agentName: agent.name,
                              modelID: route.id, files: files)
        omittedFiles = nil
        if !files.isEmpty, let userMessageID = activeRun?.userMessageID {
            sentFiles[userMessageID] = files.compactMap(\.attachment)
            for file in files {
                if let id = file.attachment?.id, let thumbnail = file.thumbnail { previews[id] = thumbnail }
            }
        }
        startStream(runID: start.runID, initial: start)
    }

    func refreshThread() {
        let settlesRequestedStop = activeRun?.stopAcknowledged == true || stoppingSharedRunID != nil
        guard ravenVisibilityEnabled || settlesRequestedStop,
              let client, !usesLegacyThread || (!isRunActive && (legacyRetryAt ?? .distantPast) <= now()) else { return }
        guard threadTask == nil else {
            threadRefreshPending = true
            return
        }
        performThreadRequest { controller, request in
            try await controller.readThread(client, before: nil, request: request)
        }
    }

    /// Asks again after a refresh that failed, so Send cannot stay off when no window is polling.
    private func recoverThread() {
        guard usesLegacyThread || (threadTask == nil && (unreadRunEnd != nil || needsLatestPage)) else { return }
        refreshThread()
    }

    func loadOlderMessages() {
        guard ravenVisibilityEnabled, threadTask == nil, hasOlderMessages, let client,
              let before = history?.rows.first?.sequence else { return }
        isLoadingOlder = true
        performThreadRequest { controller, request in
            try await controller.readThread(client, before: before, request: request)
        }
    }

    func clearConversation(generation reviewedGeneration: String) {
        guard ravenVisibilityEnabled, canClearThread, let client else { return }
        guard history?.generation == reviewedGeneration else {
            historyError = "The conversation changed on another device. Review it before clearing."
            return
        }
        cancelThreadRequest()
        isClearingThread = true
        performThreadRequest { controller, request in
            let page = try await client.clearThread(generation: reviewedGeneration)
            guard controller.isCurrentThreadRequest(request) else { return }
            controller.installThread(page, replacing: true, older: false)
            controller.unreadRunEnd = nil
            controller.editConversation { $0.error = nil }
        }
    }

    private func performThreadRequest(
        _ work: @escaping @MainActor (NativeAccountRavenController, UUID) async throws -> Void
    ) {
        let request = UUID()
        threadRequest = request
        threadTask = Task { [weak self] in
            guard let self, self.isCurrentThreadRequest(request) else { return }
            do {
                try await work(self, request)
                guard self.isCurrentThreadRequest(request) else { return }
                self.historyError = nil
            } catch {
                guard self.isCurrentThreadRequest(request) else { return }
                if let status = self.authorizationFailure(error) {
                    self.revokeForFailure(status)
                    return
                }
                if case .server(409, "thread_changed")? = error as? NativeAccountRavenError {
                    self.needsLatestPage = true
                    self.historyError = "The conversation changed on another device. Try again after it reloads."
                    self.threadRefreshPending = true
                } else if Self.isRateLimited(error) {
                    self.historyError = Self.cloudBusyMessage
                } else {
                    self.historyError = self.isClearingThread
                        ? "Couldn't clear the conversation. Try again." : "Couldn't load Raven history. Try again."
                }
            }
            let refresh = self.threadRefreshPending
            self.threadRefreshPending = false
            self.threadTask = nil
            self.isLoadingOlder = false
            self.isClearingThread = false
            if refresh { self.refreshThread() }
        }
    }

    private func readThread(_ client: any NativeAccountRavenServing, before: Int?, request: UUID) async throws {
        if let account = scope?.account {
            let saved = try withdrawalRecords.load(account)
            if !saved.isSubset(of: withdrawnReplies) {
                withdrawnReplies.formUnion(saved)
                if let current = history {
                    history?.rows = sanitizeReplyRows(current.rows, chatID: current.chatID, generation: current.generation)
                }
            }
            if let pending = pendingWithdrawalRecords[account] {
                for id in pending { try withdrawalRecords.save(id, account: account) }
                pendingWithdrawalRecords[account] = nil
            }
        }
        var cursor = (needsLatestPage || usesLegacyThread) ? nil : history
        let older = before != nil && cursor != nil
        let runEnd = unreadRunEnd
        while isCurrentThreadRequest(request) {
            let prior = cursor
            let after = older ? nil : cursor.map { $0.rows.last?.sequence ?? 0 }
            let page: NativeAccountRavenThread
            do {
                page = try await client.thread(generation: prior?.generation, after: after, before: older ? before : nil)
            } catch {
                guard isCurrentThreadRequest(request) else { return }
                if case .server(let status, _)? = error as? NativeAccountRavenError, status == 400 || status == 404 {
                    if prior != nil {
                        return try await probeThread(client, request: request)
                    }
                    useLegacyThread()
                    return
                }
                throw error
            }
            guard isCurrentThreadRequest(request) else { return }
            installThread(page, replacing: false, older: older)
            needsLatestPage = false
            guard !older, !page.reset, page.hasMore else {
                if !older { markRunEndRead(runEnd) }
                return
            }
            cursor = history
            guard let next = cursor?.rows.last?.sequence, next > (after ?? 0) else {
                throw NativeAccountRavenError.invalidResponse
            }
        }
    }

    /// A run that ended during the read needs another one.
    private func markRunEndRead(_ end: UUID?) {
        if unreadRunEnd == end { unreadRunEnd = nil }
    }

    private func probeThread(_ client: any NativeAccountRavenServing, request: UUID) async throws {
        let runEnd = unreadRunEnd
        do {
            let page = try await client.thread(generation: nil, after: nil, before: nil)
            guard isCurrentThreadRequest(request) else { return }
            installThread(page, replacing: false, older: false)
            needsLatestPage = false
            markRunEndRead(runEnd)
        } catch {
            guard isCurrentThreadRequest(request) else { return }
            if case .server(let status, _)? = error as? NativeAccountRavenError, status == 400 || status == 404 {
                useLegacyThread()
            } else {
                throw error
            }
        }
    }

    private func useLegacyThread() {
        // An in-flight shared run still belongs to its generation. Resolve it before switching transports.
        guard activeRun == nil else { return }
        legacyRetryAt = now().addingTimeInterval(60)
        guard !usesLegacyThread else { return }
        usesLegacyThread = true
        updateAttachmentOffer()
        needsLatestPage = false
        if let selectedAgentID {
            var legacy = conversations[selectedAgentID] ?? Conversation()
            if !sharedConversation.draft.isEmpty { legacy.draft = sharedConversation.draft }
            if let choice = sharedConversation.explicitModelID { legacy.explicitModelID = choice }
            conversations[selectedAgentID] = legacy
        }
    }

    private func installThread(_ page: NativeAccountRavenThread, replacing: Bool, older: Bool) {
        let headChanged = history?.chatID != page.chatId || history?.generation != page.generation ||
            (!older && history?.headSequence != page.headSequence)
        let previousLatest = history?.rows.last?.sequence
        let incoming = sanitizeReplyRows(page.messages, chatID: page.chatId, generation: page.generation)
        if usesLegacyThread {
            guard activeRun == nil else { return }
            if let legacy = currentConversation {
                sharedConversation.draft = legacy.draft
                sharedConversation.explicitModelID = legacy.explicitModelID
                sharedConversation.recoverableDraft = legacy.recoverableDraft
            }
        }
        if replacing || page.reset || history?.generation != page.generation || history?.chatID != page.chatId {
            if history != nil {
                if !replacing, let run = activeRun, !run.attemptedStart { tray.restore(run.files) }
                if replacing { tray.removeAll() } else { tray.conversationChanged() }
                endSavedFileWork()
            }
            if let run = activeRun {
                activeRun = nil
                streamTask?.cancel()
                streamTask = nil
                deadlineTask?.cancel()
                cancelActions()
                // An attempted Start may already have committed, even before its first event.
                if !run.attemptedStart && sharedConversation.draft.isEmpty { sharedConversation.draft = run.start.text }
            }
            history = ThreadHistory(page, rows: incoming)
            sharedConversation.messages.removeAll()
            sharedConversation.expiredPrompt = nil
            sharedConversation.recoverableDraft = nil
            if isThreadFull { sharedConversation.error = nil }
            isThreadFull = false
        } else if var current = history {
            current.merge(page, rows: incoming, older: older)
            if !older, !withdrawnReplies.isEmpty, let last = current.rows.last, last.sequence > page.headSequence {
                current.rows.removeAll {
                    $0.sequence > page.headSequence && isWithdrawnReply($0, chatID: page.chatId, generation: page.generation)
                }
            }
            history = current
        }
        if !sharedConversation.messages.isEmpty, let history {
            let committedIDs = Set(history.rows.map(Self.messageID))
            sharedConversation.messages.removeAll { committedIDs.contains($0.id) }
        }
        usesLegacyThread = false
        legacyRetryAt = nil
        needsLatestPage = false
        updateAttachmentOffer()
        if headChanged {
            privacyChoices = .init()
        }
        if bindingSupportsPrivacy && !older && !page.hasMore &&
            (headChanged || previousLatest != history?.rows.last?.sequence) && !hasCurrentPrivacyReview {
            reloadDirectory()
        }
        if let run = activeRun {
            let id = run.start.runID
            if page.activeRunId == id || page.messages.contains(where: { $0.runId == id && $0.role == .user }) {
                activeRun?.confirmedInThread = true
            }
            if run.stopAcknowledged && !older && page.activeRunId != id { finish(stopped: true) }
        } else if let stoppingID = stoppingSharedRunID, history?.activeRunID != stoppingID {
            cancelActions()
        }
    }

    private func isCurrentThreadRequest(_ request: UUID) -> Bool {
        threadRequest == request && client != nil && !Task.isCancelled
    }

    private func cancelThreadRequest() {
        threadRequest = UUID()
        threadTask?.cancel()
        threadTask = nil
        threadRefreshPending = false
        isLoadingOlder = false
        isClearingThread = false
    }

    private func resetThreadState() {
        history = nil
        sharedConversation = Conversation()
        usesLegacyThread = false
        legacyRetryAt = nil
        needsLatestPage = false
        unreadRunEnd = nil
        historyError = nil
        privacyReview = nil
        reviewSelectedRoute()
        isThreadFull = false
    }

    private static let cloudBusyMessage = "Fusion Cloud is busy. Try again in a moment."

    private static func isRateLimited(_ error: Error) -> Bool {
        if case .temporary(429, _)? = error as? NativeAccountRavenError { return true }
        return false
    }

    private func revokeForFailure(_ status: Availability) {
        let failedDraft = activeRun.flatMap { $0.attemptedStart ? nil : $0.start.text }
        let existing = currentConversation
        revokePresentation(status)
        if let existing, !existing.draft.isEmpty { sharedConversation.draft = existing.draft }
        else if let failedDraft { sharedConversation.draft = failedDraft }
        sharedConversation.explicitModelID = existing?.explicitModelID
        if let failedDraft, failedDraft != sharedConversation.draft {
            sharedConversation.recoverableDraft = failedDraft
        }
    }

    private func startStream(runID: UUID, initial: NativeAccountRavenStart?) {
        guard let client, let run = activeRun else { return }
        let generation = generation
        let remaining = max(0, run.deadline.timeIntervalSince(now()))
        deadlineTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            guard let self, let current = self.currentRun(runID, generation: generation) else { return }
            if current.reconnecting {
                self.failRun("Couldn't confirm the reply. Check the conversation before sending again.", code: "connection_ended",
                             httpStatus: current.temporaryStatus)
            } else {
                self.handleRunError("run_expired")
            }
        }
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
        var malformedCursor: Int?
        while let run = currentRun(runID, generation: generation) {
            let before = now()
            let deadline = run.deadline
            guard before < deadline else {
                failRun("Couldn't confirm the reply. Check the conversation before sending again.", code: "connection_ended",
                        httpStatus: run.temporaryStatus)
                return
            }
            let start = pendingStart
            pendingStart = nil
            var retryAfter: TimeInterval?
            do {
                let events: AsyncThrowingStream<NativeAccountRavenEvent, Error>
                let onOmitted: @Sendable (NativeAccountRavenOmittedFiles) -> Void = { [weak self] files in
                    Task { @MainActor in self?.noteOmitted(files, runID: runID) }
                }
                if let start {
                    activeRun?.attemptedStart = true
                    events = try await client.start(start, onOmitted: onOmitted)
                } else {
                    events = try await client.resume(runID: runID, after: run.sequence, wireID: run.start.wireRunID, onOmitted: onOmitted)
                }
                for try await event in events {
                    guard let current = currentRun(runID, generation: generation) else { return }
                    guard event.runID == runID, event.seq > 0, event.seq - 1 == current.sequence else {
                        throw NativeAccountRavenError.invalidResponse
                    }
                    activeRun?.sequence = event.seq
                    activeRun?.lastFrameType = event.kind.frameType
                    activeRun?.reconnecting = false
                    interruptions = 0
                    activeRun?.temporaryStatus = nil
                    apply(event.kind)
                }
            } catch {
                guard let current = currentRun(runID, generation: generation) else { return }
                if let status = authorizationFailure(error) {
                    revokeForFailure(status)
                    return
                }
                switch error as? NativeAccountRavenError {
                case .server(let status, let code):
                    let refused = start != nil && Self.explicitStartRefusals.contains(code)
                    handleRunError(code, httpStatus: status, refusal: refused ? .recognizedCode : nil)
                    return
                case .startRefused(let status, let code):
                    if start != nil, !current.admitted, !current.confirmedInThread {
                        handleRunError(code, httpStatus: status,
                            refusal: .confirmed(keepCurrentDraft: current.draftEditedAfterStart))
                        return
                    }
                case .temporary(let status, let delay):
                    activeRun?.temporaryStatus = status
                    retryAfter = delay
                case .invalidResponse:
                    let cursor = activeRun?.sequence ?? 0
                    if malformedCursor == cursor {
                        failRun("Cloud returned an invalid Raven stream. Check the conversation before sending again.",
                                code: "invalid_response")
                        return
                    }
                    // The server may have accepted Start before its response was damaged.
                    malformedCursor = cursor
                case nil:
                    if error is CancellationError { return }
                }
            }
            guard currentRun(runID, generation: generation) != nil else { return }
            activeRun?.reconnecting = true
            interruptions = now().timeIntervalSince(before) >= 30 ? 0 : min(interruptions + 1, 5)
            let backoff = 0.25 * Double(1 << interruptions)
            let delay = min(max(backoff, retryAfter ?? 0), max(0, deadline.timeIntervalSince(now())))
            do { try await sleep(.seconds(delay)) } catch { return }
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

    private static let explicitStartRefusals: Set<String> = [
        "agent_unavailable", "agent_offline", "model_unavailable", "start_expired", "run_busy",
        "thread_changed", "thread_limit", "route_changed", "context_changed", "privacy_upgrade_required",
        "account_raven_disabled", "invalid_request",
        "vision_required", "attachments_unavailable", "attachment_unavailable", "attachment_not_ready",
        "stale_generation", "attachment_history_changed", "attachment_count_limit", "attachment_turn_size_limit"
    ]

    private func handleRunError(_ suppliedCode: String, httpStatus: Int? = nil, refusal: StartRefusal? = nil) {
        let code = NativeAccountRavenError.safeCode(suppliedCode)
        let message = switch code {
        case "start_expired": "That prompt took too long to reach Raven. Send it again."
        case "model_unavailable": "The selected model is unavailable. Choose a model to send again."
        case "agent_unavailable": "This Raven node is unavailable. Check that it's linked and online."
        case "agent_offline": "This Raven node is offline. Try again when it's back online."
        case "run_busy" where !usesLegacyThread || httpStatus == 409: "Raven is busy with another message."
        case "run_busy": "Raven is already replying. Try again when the reply finishes."
        case "thread_changed": "The conversation changed on another device. Try again after it reloads."
        case "route_changed": "The model's route changed. Choose the model again before you send."
        case "context_changed": "Synced context permission changed. Review what this message will share."
        case "privacy_upgrade_required": "This Cloud connection needs Raven privacy support before you can send."
        case "thread_limit": "This conversation is full. Clear it to keep chatting."
        case "run_failed": "Raven couldn't complete the model run. Try again, or pick another model."
        case "run_expired": "This Raven run expired. Send your message again."
        case "reply_too_large": "Raven's reply was too large for Cloud. Try asking for a shorter reply."
        case "run_not_found": "Cloud no longer has this Raven run. Send your message again."
        case "run_conflict": "This Raven run changed on Cloud. Send your message again."
        case "rate_limited" where refusal != nil: "Fusion Cloud is busy. Your message wasn’t sent to Raven. Try again in a moment."
        case "rate_limited": "Raven is busy. Try again in a moment."
        case "vision_required": NativeRavenAttachmentProblem.vision
        case "attachments_unavailable", "attachment_processor_unavailable":
            "Attachments are unavailable for this route. Your draft is still here."
        case "attachment_unavailable", "attachment_not_ready", "stale_generation":
            "A file is no longer available. Remove it and add it again."
        case "attachment_history_changed": "The earlier files changed. Review your message and send again."
        case "attachment_count_limit", "attachment_turn_size_limit": NativeRavenAttachmentProblem.limits
        case "account_raven_disabled": "Account Raven is turned off on this Cloud server."
        default:
            if case .confirmed? = refusal { "Cloud refused the request. Your message wasn’t sent to Raven. Try again." }
            else { "Raven couldn't finish the reply (code: \(code))" }
        }
        if code == "agent_offline" { availability = .offline }
        if code == "agent_unavailable" { availability = .unavailable }
        let expiredPrompt = code == "start_expired" && refusal?.restoresDraft == true ? activeRun?.start.text : nil
        if code == "thread_changed" {
            needsLatestPage = true
            cancelThreadRequest()
        }
        if code == "context_changed", let run = activeRun, refusal == nil || run.admitted || run.confirmedInThread {
            withdrawReply(for: run)
        }
        if code == "thread_limit" { isThreadFull = true }
        if ["route_changed", "context_changed", "privacy_upgrade_required", "vision_required",
            "attachments_unavailable", "attachment_history_changed"].contains(code) {
            privacyReview = nil
            privacyChoices = .init()
            if code == "route_changed" { routeRequiresSelection = true }
            reloadDirectory()
        }
        failRun(message, code: code, httpStatus: httpStatus, refusal: refusal)
        if ["attachment_unavailable", "attachment_not_ready", "stale_generation"].contains(code) { tray.filesUnavailable() }
        if let expiredPrompt { editConversation { $0.expiredPrompt = expiredPrompt } }
        if code == "model_unavailable" { reloadDirectory() }
    }

    private func withdrawReply(for run: ActiveRun) {
        if let account = scope?.account, let generation = run.start.threadGeneration {
            let id = NativeRavenWithdrawalRecords.replyID(chatID: run.start.chatID, generation: generation, runID: run.start.runID)
            withdrawnReplies.insert(id)
            do { try withdrawalRecords.save(id, account: account) }
            catch { pendingWithdrawalRecords[account, default: []].insert(id) }
            if let current = history {
                history?.rows = sanitizeReplyRows(current.rows, chatID: current.chatID, generation: current.generation)
            }
        }
        let approvalPrefix = "approval:" + run.start.runID.uuidString + ":"
        editConversation {
            $0.messages.removeAll { $0.id == run.replyMessageID || $0.id.hasPrefix(approvalPrefix) }
        }
        needsLatestPage = true
        cancelThreadRequest()
    }

    private func isWithdrawnReply(_ row: NativeAccountRavenThread.Message, chatID: UUID, generation: String) -> Bool {
        row.role == .assistant && !withdrawnReplies.isEmpty &&
            withdrawnReplies.contains(NativeRavenWithdrawalRecords.replyID(chatID: chatID, generation: generation, runID: row.runId))
    }

    private func sanitizeReplyRows(_ rows: [NativeAccountRavenThread.Message], chatID: UUID,
                                   generation: String) -> [NativeAccountRavenThread.Message] {
        guard !withdrawnReplies.isEmpty else { return rows }
        return rows.map { row in
            guard isWithdrawnReply(row, chatID: chatID, generation: generation) else { return row }
            // Keep the server cursor and nothing from the withdrawn answer.
            return .init(sequence: row.sequence, runId: row.runId, createdAt: row.createdAt,
                         role: .assistant, text: "", model: nil)
        }
    }

    private func failRun(_ message: String, code: String, httpStatus: Int? = nil, refusal: StartRefusal? = nil) {
        guard let run = activeRun else { return }
        lastFailedRun = FailedRun(time: now(), runSuffix: String(run.start.runID.uuidString.suffix(4)),
            modelID: Self.diagnosticModelID(run.modelID), lastFrameType: run.lastFrameType,
            lastSequence: run.sequence, httpStatus: httpStatus, code: NativeAccountRavenError.safeCode(code))
        var message = message
        if refusal == nil && !run.admitted && !run.confirmedInThread && run.lastFrameType == nil {
            if !run.start.text.isEmpty { editConversation { $0.recoverableDraft = run.start.text } }
            // Cloud may hold these files in a message already, so they cannot go again as they are.
            if !run.files.isEmpty { message += " Add its files again before resending." }
        }
        finish(error: message, restoreDraft: refusal?.restoresDraft == true, returnFiles: refusal != nil)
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
        guard ravenVisibilityEnabled, let client else { return }
        let generation = generation
        Task { [weak self] in await self?.refreshDirectory(client, generation: generation) }
    }

    private func finish(error: String? = nil, stopped: Bool = false, restoreDraft: Bool = false,
                        returnFiles: Bool = false) {
        guard let run = activeRun else { return }
        activeRun = nil
        unreadRunEnd = UUID()
        streamTask?.cancel()
        streamTask = nil
        deadlineTask?.cancel()
        deadlineTask = nil
        cancelActions()
        if returnFiles && !run.admitted && !run.confirmedInThread {
            sentFiles[run.userMessageID] = nil
            tray.restore(run.files)
        }
        let approvalPrefix = "approval:" + run.start.runID.uuidString + ":"
        editConversation {
            if restoreDraft && (usesLegacyThread || (!run.admitted && !run.confirmedInThread)) {
                if $0.draft.isEmpty { $0.draft = run.start.text }
                else if $0.draft != run.start.text, !run.start.text.isEmpty { $0.recoverableDraft = run.start.text }
            }
            $0.error = error
            if !usesLegacyThread && (error != nil || stopped) {
                $0.messages.removeAll { $0.id == run.replyMessageID }
            }
            for index in $0.messages.indices {
                if $0.messages[index].id == run.replyMessageID {
                    $0.messages[index].kind = .reply(isStreaming: false)
                } else if $0.messages[index].id.hasPrefix(approvalPrefix),
                          case .approval(_, _, nil) = $0.messages[index].kind {
                    $0.messages[index].kind = .status
                    $0.messages[index].text = "Approval outcome unavailable."
                }
            }
            if stopped && usesLegacyThread {
                $0.messages.append(.init(id: "stop:" + run.start.runID.uuidString, text: "Reply stopped.", kind: .status))
            }
        }
        refreshThread()
    }

    func stop() {
        guard let client else { return }
        guard let run = activeRun else {
            if hasSharedRun, let id = history?.activeRunID, let wireID = history?.activeRunWireID,
               stoppingSharedRunID == nil {
                stopSharedRun(id, wireID: wireID, client: client)
            }
            return
        }
        guard !run.stopping else { return }
        if !run.attemptedStart {
            finish(stopped: true, restoreDraft: true, returnFiles: true)
            return
        }
        activeRun?.stopping = true
        editConversation { $0.error = nil }
        submitStop(runID: run.start.runID, client: client)
    }

    private func stopSharedRun(_ id: UUID, wireID: String, client: any NativeAccountRavenServing) {
        let generation = generation
        stoppingSharedRunID = id
        editConversation { $0.error = nil }
        actionTasks["stop"] = Task { [weak self] in
            guard let self, self.isCurrent(generation), self.stoppingSharedRunID == id else { return }
            do {
                try await client.stop(runID: id, wireID: wireID)
            } catch {
                guard self.isCurrent(generation), self.stoppingSharedRunID == id else { return }
                if let status = self.authorizationFailure(error) { self.revokeForFailure(status); return }
                self.editConversation { $0.error = "Cloud couldn't confirm Stop. Try again." }
            }
            guard self.isCurrent(generation), self.stoppingSharedRunID == id else { return }
            self.stoppingSharedRunID = nil
            self.actionTasks["stop"] = nil
            self.refreshThread()
        }
    }

    private func submitStop(runID id: UUID, client: any NativeAccountRavenServing) {
        let generation = generation
        let wasAdmitted = activeRun?.admitted == true
        actionTasks["stop"] = Task { [weak self] in
            guard let self, let run = self.currentRun(id, generation: generation) else { return }
            do {
                try await client.stop(runID: id, wireID: run.start.wireRunID)
                guard let current = self.currentRun(id, generation: generation) else { return }
                if current.reconnecting {
                    self.finish(stopped: true)
                } else if !self.usesLegacyThread {
                    self.activeRun?.stopAcknowledged = true
                    self.refreshThread()
                }
            } catch {
                guard let current = self.currentRun(id, generation: generation) else { return }
                if let status = self.authorizationFailure(error) { self.revokeForFailure(status); return }
                if case .server(404, "run_not_found")? = error as? NativeAccountRavenError, !wasAdmitted {
                    self.actionTasks["stop"] = nil
                    if current.admitted {
                        self.submitStop(runID: id, client: client)
                        return
                    }
                }
                self.activeRun?.stopping = false
                self.editConversation {
                    $0.error = Self.isRateLimited(error)
                        ? "Cloud couldn't confirm Stop. Fusion Cloud is busy. Try again in a moment."
                        : "Cloud couldn't confirm Stop. Try again."
                }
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
        guard hasApprovalAuthority,
              let message = messages.first(where: { $0.id == approvalMessageID(approvalID, runID: runID) }),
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
                let winner = try await client.decide(runID: id, approvalID: approvalID, allow: allow,
                                                     wireID: self.activeRun?.start.wireRunID)
                guard self.currentRun(id, generation: generation) != nil else { return }
                self.applyDecision(approvalID, allow: winner, runID: id)
            } catch {
                guard self.currentRun(id, generation: generation) != nil else { return }
                if let status = self.authorizationFailure(error) { self.revokeForFailure(status); return }
                self.activeRun?.pendingDecisions.removeValue(forKey: approvalID)
                if self.approvalIsPending(approvalID, runID: id) {
                    self.editConversation {
                        $0.error = Self.isRateLimited(error) ? Self.cloudBusyMessage :
                            "Cloud couldn't confirm the approval decision. Try again."
                    }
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
        stoppingSharedRunID = nil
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
            defaultModelID: "fixture-model", localityByModelID: ["fixture-model": "local"])
        availability = mode == .offline ? .offline : .online
        advertisesAccount = true
        agents = [agent]
        selectedAgentID = agent.id
        usesLegacyThread = true
        conversations = [agent.id: Conversation()]
        activeRun = nil
        guard mode == .approval else { return }
        let route = NativeAccountRavenPrivacyRoute(agentID: agent.id, id: "fixture-model", label: "Studio model",
            provider: "fixture", locality: .local, destinationId: "fixture-recipient", routeRevision: "fixture-route")
        let thread = NativeAccountRavenPrivacyReview.Thread(chatId: UUID(), generation: "fixture-thread", headSequence: 0)
        let review = NativeAccountRavenPrivacyReview(sessionScope: "fixture-session", thread: thread,
            context: .init(enabled: false, revision: 0),
            agents: [.init(id: agent.id, name: agent.name, status: agent.status, models: [route], defaultModelId: route.id)])
        privacyReview = review
        let start = NativeAccountRavenStart(agentID: agent.id, runID: UUID(), chatID: thread.chatId,
            text: "Review the project's onboarding notes.", modelID: route.id, sentAt: 1, threadGeneration: thread.generation,
            privacyReview: .init(review: review, route: route))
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

/// Empty, additive marker directories avoid keeping answer text or overwriting another
/// instance's record. The namespace follows the account across renewed sessions.
private struct NativeRavenWithdrawalRecords {
    private var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.obsidian-raven.fusion.mac.dev", isDirectory: true)
            .appendingPathComponent("RavenWithdrawals", isDirectory: true)
    }

    func load(_ account: NativeAccountKey) throws -> Set<String> {
        do { return Set(try FileManager.default.contentsOfDirectory(atPath: directory(account).path)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
    }

    func save(_ id: String, account: NativeAccountKey) throws {
        let marker = directory(account).appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    static func replyID(chatID: UUID, generation: String, runID: UUID) -> String {
        digest([chatID.uuidString, generation, runID.uuidString])
    }

    private func directory(_ account: NativeAccountKey) -> URL {
        root.appendingPathComponent(
            Self.digest([account.issuer.rawValue, account.ownerId]), isDirectory: true
        )
    }

    private static func digest(_ fields: [String]) -> String {
        let framed = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return NativeDeviceLinkCrypto.base64url(Data(SHA256.hash(data: Data(framed.utf8))))
    }
}
