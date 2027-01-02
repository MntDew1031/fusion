import Foundation
import FusionCore
import Observation

enum NativeChatInitialSelection: Equatable {
    case freshDefault
    case restored(UUID?)
}

@MainActor
protocol NativeChatArchivePaging: AnyObject {
    var supportsReadOnlyArchivePaging: Bool { get }
    func hasEarlierArchivedHistory(threadID: UUID) -> Bool
    func readOnlyArchivePage(
        threadID: UUID,
        before cursor: NativeChatLogicalHistoryPageCursor?
    ) async throws -> NativeChatLogicalHistoryPage
}

extension NativeChatLibraryService: NativeChatArchivePaging {}

struct NativeChatPaneMessage: Identifiable, Equatable, Sendable {
    let id: UUID
    let role: NativeChatRole
    let content: String
    let reasoning: String?
    let fileAssistance: NativeChatFileAssistanceMarker?
    let memoryCitation: NativeMemoryCitationReceipt?
    let hostedPresentation: NativeChatHostedPresentation?
    let localAttachments: [NativeChatLocalAttachment]?

    init(id: UUID = UUID(), role: NativeChatRole, content: String, fileAssistance: NativeChatFileAssistanceMarker? = nil,
         memoryCitation: NativeMemoryCitationReceipt? = nil, reasoning: String? = nil,
         hostedPresentation: NativeChatHostedPresentation? = nil,
         localAttachments: [NativeChatLocalAttachment]? = nil) {
        self.id = id
        self.role = role
        self.content = content
        self.reasoning = reasoning
        self.fileAssistance = fileAssistance
        self.memoryCitation = memoryCitation
        self.hostedPresentation = hostedPresentation
        self.localAttachments = localAttachments
    }
}

struct NativeChatPaneBranchConfirmation: Identifiable, Equatable, Sendable {
    let confirmation: NativeChatBranchConfirmation
    let paneID: UUID
    let sourceThreadID: UUID
    let selectionGeneration: UInt64

    var id: UUID { confirmation.id }
    var kind: NativeChatThreadLineageKind { confirmation.kind }
    var sourceThreadRevision: UInt64 { confirmation.sourceThreadRevision }
    var targetMessageID: UUID { confirmation.targetMessageID }
    var targetMessageContent: String { confirmation.targetMessageContent }
}

enum NativeChatBranchInputPhase: Equatable { case request, confirmation(UUID) }

struct NativeChatProjectSendError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Presentation-only context for a run that has delivered a terminal result but
/// whose exact native owner has not settled. This never changes admission or
/// cleanup ownership; it only keeps the last visible tool event available to
/// explain why the composer is temporarily unavailable.
struct NativeChatRuntimeCleanupPresentation: Equatable, Sendable {
    let state: NativeRuntimeCleanupState
    let lastToolActivity: String?
    var failureMessage: String? = nil

    var headline: String {
        switch state {
        case .pending:
            return "Waiting for model run cleanup"
        case .ownershipUnknown:
            return "Could not verify model run cleanup"
        case .settled:
            return "Model run cleanup settled"
        }
    }

    var detail: String {
        [failureMessage, cleanupDetail.isEmpty ? nil : cleanupDetail].compactMap { $0 }.joined(separator: "\n\n")
    }

    var cleanupDetail: String {
        let cleanup: String
        switch state {
        case .pending:
            cleanup = NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription
        case .ownershipUnknown:
            cleanup = NativeChatLibraryServiceError.runtimeCleanupUnknown.localizedDescription
        case .settled:
            cleanup = ""
        }
        return cleanup
    }

    var systemImage: String {
        switch state {
        case .pending: "hourglass"
        case .ownershipUnknown: "exclamationmark.triangle"
        case .settled: "checkmark.circle"
        }
    }
}

/// Observation's onChange runs synchronously before a model-store mutation. Its
/// cancellation must not wait for a MainActor hop while a sidecar write is queued.
private final class NativeChatMemoryCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var original: Task<Void, Never>?
    func install(_ task: Task<Void, Never>?) { lock.withLock { original = task } }
    func cancel() { let task = lock.withLock { original }; task?.cancel() }
    func clear() { lock.withLock { original = nil } }
}

@MainActor
@Observable
final class NativeStreamingChatMessage {
    fileprivate(set) var text = ""
    fileprivate(set) var reasoning: String?
    fileprivate(set) var startedAt: Date?
    @ObservationIgnored fileprivate(set) var revision: UInt64 = 0
}

@MainActor
@Observable
final class NativeChatPaneStore {
    enum State: Equatable {
        case idle
        case preparing(requestID: String)
        case running(requestID: String)
        case cancelling(requestID: String)
        case branching(operationID: UUID)
        case failed
        case closed
    }

    static let maximumRetainedMessages = 100

    let paneID: UUID
    private(set) var fileAssistance: NativeFileAssistanceStore?
    private(set) var projectChatContext = NativeProjectChatContext()
    var projectChatContextProfileID: LocalProfileID? { library?.ownerID }

    func addProjectChatContext(_ item: NativeProjectChatContext.Item, selection: ProjectSelectionContext)
        -> NativeProjectChatContext.AddResult {
        projectChatContext.add(item, selection: selection)
    }

    func removeProjectChatContext(_ item: NativeProjectChatContext.Item) { projectChatContext.remove(item) }

    func clearProjectChatContext() {
        if projectChatContext.selection != nil { projectChatContext = .init() }
    }

    let composerMemoryVaultAccess: NativeMemoryVaultAccess
    private(set) var composerAttachments: [NativeComposerAttachment] = []
    private var retryableAttachments: AttachmentRetry?
    @ObservationIgnored var composerAttachmentsDidChange: (@MainActor () -> Void)?
    private var linkedPhoneInput: (text: String, revision: UUID, origin: NativeLinkedPhoneOrigin?)?
    private var sendInput: String { linkedPhoneInput?.text ?? draft }
    var hasComposerInput: Bool {
        !sendInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !composerAttachments.isEmpty
    }
    var composerPrompt: String {
        let text = sendInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty && !composerAttachments.isEmpty ? "Review the attached context." : text
    }

    func composerHistoryPreview() async -> NativeComposerContextPreview.History? {
        guard !isRunning else { return nil }
        if let library, let threadID = selectedThreadID, let thread = library.thread(id: threadID) {
            do {
                if library.usesFolderStorage {
                    let capture = try await library.captureFolderContext(threadID: threadID, expectedRevision: thread.revision,
                        maximumMessages: NativeRuntimeProtocolV1.maximumHistoryMessages,
                        maximumUTF8Bytes: NativeChatContextBudget.maximumUTF8Bytes, readOnly: true)
                    try Task.checkCancellation()
                    guard selectedThreadID == threadID, !isRunning else { return nil }
                    let history = try NativeChatContextAssembly.folderHistory(capture, prompt: "", budget: .nativeDefault)
                    return .init(history, requiresPreparation: capture.hasMore)
                }
                let history = try NativeChatRequestHistoryProjector.history(from: thread,
                    excludingPromptMessageID: nil, prompt: "", requireComplete: true)
                return .init(history)
            } catch NativeChatContextPlanningError.contextTooLarge,
                    NativeChatRequestHistoryProjector.Failure.contextTooLarge {
                return .init([], requiresPreparation: true)
            } catch {
                return nil
            }
        }
        return .init(requestHistory())
    }

    private var ownSkillPicks: [NativeSkillPick] = []
    private struct CreatorContinuation {
        let revision: UUID
        let selection: UInt64
        let reply: UUID
    }
    @ObservationIgnored private var creatorContinuation: CreatorContinuation?
    /// Skills for the next message of the selected chat only.
    var skillPicks: [NativeSkillPick] {
        get {
            guard let library, let selectedThreadID else { return ownSkillPicks }
            return library.skillPicks[selectedThreadID] ?? []
        }
        set {
            guard newValue != skillPicks else { return }
            if let library, let selectedThreadID { library.skillPicks[selectedThreadID] = newValue.isEmpty ? nil : newValue }
            else { ownSkillPicks = newValue }
        }
    }

    var canPickSkill: Bool { skillPicks.count < NativeSkillPick.maximum }

    func pick(_ skill: NativeSkill) {
        guard canPickSkill, !skillPicks.contains(where: { $0.id == skill.id }) else { return }
        skillPicks.append(.init(id: skill.id, name: skill.name))
    }

    /// The first message of a new chat creates that chat, so its skills follow it there.
    func moveFreshSkillPicks(_ picks: [NativeSkillPick]) {
        ownSkillPicks = []
        skillPicks = picks
    }

    func removePick(_ pick: NativeSkillPick) { skillPicks.removeAll { $0.id == pick.id } }

    /// The text of the picked skills as it is now. A deleted skill is an error, never a silent gap.
    private func sentSkills(_ picks: [NativeSkillPick], continuingCreator: Bool = false) throws -> [NativeSentSkill] {
        guard linkedPhoneInput == nil else { return [] }
        if picks.isEmpty {
            guard continuingCreator, let creator = continuedCreator else { return [] }
            return [NativeSentSkill(creator)]
        }
        guard fileAssistance?.contextPresentation == nil else { throw NativeSkillSendError.fileAssistance }
        return try picks.map {
            guard let skill = extensions?.pickable($0) else { throw NativeSkillSendError.unavailable($0.name) }
            return NativeSentSkill(skill)
        }
    }

    /// Only the next new message in this pane can continue an explicitly picked creator reply.
    private var continuedCreator: NativeSkill? {
        guard let continuation = creatorContinuation, continuation.selection == selectionGeneration,
              continuation.reply == messages.last?.id, linkedPhoneRunIsCurrent == nil,
              fileAssistance?.contextPresentation == nil, let extensions,
              extensions.creatorDraftRevision == continuation.revision else { return nil }
        return extensions.pickable(.init(id: NativeSkill.creatorID, name: NativeSkill.creatorName))
    }

    private func rememberCreatorReply(_ messageID: UUID, text: String, revision: UUID?) {
        guard let revision, !text.isEmpty, let extensions, extensions.skillsAreReady, extensions.creator.isOn,
              extensions.creatorDraftRevision == revision else { return }
        creatorContinuation = .init(revision: revision, selection: selectionGeneration, reply: messageID)
    }

    private func alwaysSkills(_ project: NativeChatProjectReference?, configuration: NativeModelConfiguration,
                              picked: [NativeSentSkill]) -> [NativeSentSkill] {
        guard linkedPhoneInput == nil, !configuration.provider.kind.isSubscription, fileAssistance?.contextPresentation == nil,
              let extensions else { return [] }
        return extensions.skills.filter { skill in
            skill.applies(.always, toProject: project?.key) && !picked.contains { $0.id == skill.id }
        }.map(NativeSentSkill.init)
    }

    /// Skills the model is told about and may load. A model without tools gets none of them.
    private func listedSkills(_ project: NativeChatProjectReference?, configuration: NativeModelConfiguration,
                              picked: [NativeSentSkill]) -> [NativeSentSkill] {
        guard linkedPhoneInput == nil, !configuration.provider.kind.isSubscription, fileAssistance?.contextPresentation == nil,
              configuration.admitsModelTools, library?.supportsToolHistory ?? true, let extensions else { return [] }
        return extensions.skills.filter { skill in
            skill.applies(.helpful, toProject: project?.key) && !picked.contains { $0.id == skill.id }
        }.map(NativeSentSkill.init)
    }

    /// Bytes of text the model can take beside its reply, or nil when that is not known.
    private static func promptRoom(_ configuration: NativeModelConfiguration) -> Int? {
        guard let policy = try? NativeChatContextBudgetPolicy.resolve(configuration.chatPlanningContextCapacity, purpose: .conversation,
            providerMaximumOutputTokens: configuration.providerMaximumOutputTokens,
            localGenerationOutputAllowanceTokens: configuration.maximumTurnOutputTokens,
            requestedOutputOverrideTokens: configuration.requestedOutputOverrideTokens) else { return nil }
        let limit = policy.capacity.limit
        return (limit - policy.outputReserve - max(128, (limit + 19) / 20)) * policy.capacity.conversationPlanningUTF8BytesPerToken
    }

    /// Stops a message whose skills cannot fit. A message that is too long by itself keeps its own error,
    /// and earlier messages are left to the model runtime, which can shorten them.
    private static func requireRoom(for skills: [NativeSentSkill], listed: [NativeSentSkill] = [], prompt: String,
                                    configuration: NativeModelConfiguration) throws {
        guard !skills.isEmpty || !listed.isEmpty else { return }
        let names = skills.map(\.name), skillBytes = skills.reduce(0) { $0 + $1.byteCount }
        if configuration.provider.kind.isSubscription {
            func fits(_ skills: [NativeSentSkill]) -> Bool {
                (try? preflightSubscriptionHistory(NativeRuntimeGenerateRequest(prompt: prompt,
                    provider: configuration.provider, subscriptionConnectionID: configuration.subscriptionConnectionID,
                    reasoningEffort: configuration.reasoningEffort, subscriptionSkills: skills))) != nil
            }
            if !fits(skills), fits([]) { throw NativeSkillSendError.tooLong(names) }
            return
        }
        guard let room = promptRoom(configuration), prompt.utf8.count <= room else { return }
        let left = room - prompt.utf8.count - skillBytes
        if left < 0 { throw NativeSkillSendError.tooLong(names) }
        if listed.reduce(0, { $0 + $1.listedByteCount }) > left { throw NativeSkillSendError.listTooLong(listed.count) }
    }

    /// For the estimate beside the message box.
    var composerSkillBytes: Int {
        guard let model = try? configurationForObservation?() else { return 0 }
        let picked = (try? sentSkills(skillPicks, continuingCreator: true))
            ?? skillPicks.compactMap { extensions?.pickable($0) }.map(NativeSentSkill.init)
        let project = threadProject ?? sideExtensionProject
        return (picked + alwaysSkills(project, configuration: model, picked: picked)).reduce(0) { $0 + $1.byteCount }
            + listedSkills(project, configuration: model, picked: picked).reduce(0) { $0 + $1.listedByteCount }
    }

    private static func failureMessage(_ error: Error, request: NativeRuntimeGenerateRequest, engineEstimatedInputTokens: Int? = nil) -> String {
        let isContext = NativeContextLimitErrorPresentation.isContextLimitError(error)
        let message: String
        if NativeContextLimitErrorPresentation.isMemoryError(error) {
            let requested = request.contextPolicy?.capacityTokens ?? NativeModelContextCapacity.fallbackLimit
            message = NativeContextLimitErrorPresentation.memoryFailureMessage(
                model: request.provider.modelId,
                requestedTokens: request.provider.kind == .ollama ? max(requested, NativeModelContextCapacity.fallbackLimit) : requested
            )
        } else if isContext {
            message = NativeContextLimitErrorPresentation.message(
                for: request, engineEstimatedInputTokens: engineEstimatedInputTokens, error: error
            )
        } else {
            message = responseFailureMessage(error, provider: request.provider.kind)
        }
        let names = request.subscriptionSkills.map(\.name) + (request.extensionBinding?.configuration.skills.map(\.name) ?? [])
        guard !names.isEmpty, isContext else { return message }
        return message + " This message also carried \(names.count == 1 ? "the skill" : "the skills") \(names.formatted(.list(type: .and)))."
    }

    /// Saved with the first sign of a reply, so a message that never reached a model names no skills.
    private func recordSkillUse(_ request: NativeRuntimeGenerateRequest, owner: NativeChatRunOwner,
                                library: NativeChatLibraryService, continuingCreator: Bool = false) async {
        guard skillUseRecordedFor != owner.requestID else { return }
        skillUseRecordedFor = owner.requestID
        let local = request.extensionBinding?.configuration.skills ?? []
        let entries = NativeSkillUse.entries(
            picked: request.subscriptionSkills.map { (id: $0.id, name: $0.name) }
                + local.filter { $0.picked == true }.map { (id: $0.id, name: $0.name) },
            always: local.filter { $0.picked != true }.map(\.name), continuingCreator: continuingCreator)
        guard !entries.isEmpty, library.supportsToolHistory else { return }
        await library.recordSkillUse(entries, owner: owner)
        if isCurrent(owner, library: library) { refreshFromLibrary() }
    }

    @ObservationIgnored private var skillUseRecordedFor: String?

    struct MissingSkillRetry: Equatable, Identifiable {
        let id = UUID()
        let names: [String]
        fileprivate let kept: [NativeSkillPick]
        fileprivate let promptID: UUID
        fileprivate let archivedPrompt: NativeChatMessageRecord?
    }

    /// A Retry waits here when a skill of the original message is gone.
    private(set) var missingSkillRetry: MissingSkillRetry?
    func cancelMissingSkillRetry() { missingSkillRetry = nil }

    func retryWithoutMissingSkills(_ retry: MissingSkillRetry) {
        guard missingSkillRetry == retry else { return }
        missingSkillRetry = nil
        if sideChatSeed != nil { retrySideChat(skills: retry.kept); return }
        guard let library, let selectedThreadID, let source = library.thread(id: selectedThreadID),
              let prompt = retry.archivedPrompt ?? source.messages.first(where: { $0.id == retry.promptID }) else { return }
        requestSameChatRetry(source: source, prompt: prompt, archived: retry.archivedPrompt != nil, skills: retry.kept)
    }

    /// The skills the user had picked for an earlier message.
    private func originalPicks(of prompt: NativeChatMessageRecord, in thread: NativeChatThreadRecord,
                               library: NativeChatLibraryService) -> [NativeSkillPick] {
        if let sent = library.sentSkillPicks[prompt.id] { return sent }
        let executions = Set(thread.executions.filter { $0.userMessageID == prompt.id }.map(\.executionID))
        return (thread.toolHistory?.records ?? []).filter { executions.contains($0.executionID) }
            .flatMap(NativeSkillUse.uses).compactMap { use in use.id.map { NativeSkillPick(id: $0, name: use.name) } }
    }

    @ObservationIgnored var composerAttachmentAdmission: @MainActor () -> Bool = { true }

    func replaceComposerAttachments(_ attachments: [NativeComposerAttachment], generation: UInt64) {
        guard !isRunning, state != .closed, selectionGeneration == generation,
              composerAttachmentAdmission() else { return }
        composerAttachments = attachments
        composerAttachmentsDidChange?()
    }

    func restoreComposerAttachments(_ attachments: [NativeComposerAttachment]) {
        composerAttachments = attachments
    }

    var localImageAttachmentNotice: String? {
        guard composerAttachments.contains(where: \.isImage),
              let model = try? configurationForObservation?(),
              !model.provider.kind.isSubscription, model.supportsVision != true else { return nil }
        return NativeComposerAttachment.SendError.incompatibleLocalImage(model.provider.modelId).errorDescription
    }

    private func runtimeComposerAttachments(_ configuration: NativeModelConfiguration,
                                            from captured: [NativeComposerAttachment]? = nil) throws -> [NativeRuntimeComposerAttachment] {
        let attachments = captured ?? composerAttachments
        guard !attachments.isEmpty else { return [] }
        guard fileAssistance?.contextPresentation == nil else { throw NativeComposerAttachment.SendError.fileAssistance }
        try validateComposerMemoryGrants(in: attachments)
        if attachments.contains(where: \.isImage), configuration.supportsVision != true {
            throw configuration.provider.kind.isSubscription
                ? NativeComposerAttachment.SendError.incompatibleImage
                : NativeComposerAttachment.SendError.incompatibleLocalImage(configuration.provider.modelId)
        }
        let runtimeAttachments = runtimeComposerAttachmentValues(from: attachments)
        if configuration.provider.kind.isSubscription {
            try NativeSubscriptionAttachmentAdmission.validate(runtimeAttachments, provider: configuration.provider.kind)
        }
        return runtimeAttachments
    }

    private func runtimeComposerAttachmentValues(from captured: [NativeComposerAttachment]? = nil) -> [NativeRuntimeComposerAttachment] {
        (captured ?? composerAttachments).map { attachment in
            let bytes: Data
            switch attachment.content {
            case .text(let text): bytes = Data(text.utf8)
            case .image(let data, _): bytes = data
            }
            return NativeRuntimeComposerAttachment(name: attachment.name, mediaType: attachment.mediaType, bytes: bytes)
        }
    }

    private func validateComposerMemoryGrants(in captured: [NativeComposerAttachment]? = nil) throws {
        for memory in (captured ?? composerAttachments).compactMap(\.memory) {
            guard memory.ownerID == library?.ownerID,
                  composerMemoryVaultAccess.grant(memory.ownerID)?.id == memory.vaultID else {
                throw NativeComposerAttachment.SendError.staleVault
            }
        }
    }

    func subscriptionAttachmentNotice(for provider: NativeLocalProviderKind, supportsVision: Bool) -> String? {
        guard provider.isSubscription, !composerAttachments.isEmpty else { return nil }
        do {
            try validateComposerMemoryGrants()
            if composerAttachments.contains(where: \.isImage), !supportsVision {
                throw NativeComposerAttachment.SendError.incompatibleImage
            }
            try NativeSubscriptionAttachmentAdmission.validate(runtimeComposerAttachmentValues(), provider: provider)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func attachmentPublication(for captured: [NativeComposerAttachment]? = nil) throws -> NativeComposerMemoryPublication? {
        guard let scope = (captured ?? composerAttachments).compactMap(\.memory).first else { return nil }
        let access = composerMemoryVaultAccess
        guard scope.ownerID == library?.ownerID, let record = access.grant(scope.ownerID),
              record.id == scope.vaultID else { throw NativeRuntimeError.cancelled }
        let gate = try NativeComposerMemoryPublication()
        _ = try access.bookmarks.observe(record, owner: gate) { [weak gate] in gate?.revoke() }
        return gate
    }

    private var presentationIsDetached = false
    private var draftValue = ""
    private(set) var draftRevision = UUID()
    var draft: String {
        get { draftValue }
        set {
            guard !presentationIsDetached, !newValue.utf8.elementsEqual(draftValue.utf8), draftAdmission(newValue) else { return }
            draftValue = newValue
            draftRevision = UUID()
            draftDidChange(newValue)
            if memoryPreparation != nil { cancelMemoryPreparation() }
            if archiveSendPreparation != nil { cancelArchiveSendPreparation() }
        }
    }
    /// Presentation restoration only. It cannot submit text or recover access.
    func restoreComposerDraft(_ text: String, revision: UUID) {
        draftValue = text
        draftRevision = revision
    }
    private(set) var messages: [NativeChatPaneMessage] = []
    @ObservationIgnored private var retryLinks: [UUID: UUID] = [:]
    @ObservationIgnored private var rawTranscriptItems: [NativeChatTranscriptItem] = []
    private var answeringModelLabels: [UUID: String] = [:]

    func answeringModel(for messageID: UUID) -> String? { answeringModelLabels[messageID] }

    private func rememberAnsweringModel(_ modelID: String?, messageID: UUID,
                                        request: NativeRuntimeGenerateRequest) {
        if NativeProviderAutomaticModel.isSelected(provider: request.provider.kind, modelID: request.provider.modelId) {
            if let modelID, NativeProviderAutomaticModel.validReportedID(modelID) {
                answeringModelLabels[messageID] = "Final answer model · \(modelID)"
            } else {
                answeringModelLabels[messageID] = "Automatic · Answering model unavailable"
            }
        } else if sideChatRoute != nil {
            answeringModelLabels[messageID] = request.provider.modelId
        }
    }
    private(set) var transcriptItems: [NativeChatTranscriptItem] = []
    private(set) var transcriptRevision: UInt64 = 0
    private(set) var isLoadingEarlierArchiveHistory = false
    private(set) var archiveHistoryErrorMessage: String?
    private(set) var archiveHistoryRetryAvailable = true
    private(set) var hasEarlierArchiveHistory = false
    @ObservationIgnored private var stoppedPreviewOwner: NativeChatRunOwner?
    private(set) var streamingResponse: String {
        get { rejoinedRun?.streamingResponse ?? ownedStreamingResponse }
        set {
            if newValue.isEmpty { stoppedPreviewOwner = nil }
            ownedStreamingResponse = newValue
        }
    }
    private var ownedStreamingResponse = "" {
        didSet {
            if ownedStreamingResponse.isEmpty { streamingReasoning = "" }
            if ownedStreamingResponse.isEmpty || oldValue.isEmpty {
                presentStreamingResponseImmediately(ownedStreamingResponse)
            } else if displayTask == nil {
                let generation = displayGeneration
                displayTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(80))
                    guard let self, !Task.isCancelled, self.displayGeneration == generation else { return }
                    self.displayTask = nil
                    self.publishStreamingResponse(self.ownedStreamingResponse)
                }
            }
        }
    }
    private(set) var streamingReasoning = "" {
        didSet {
            if streamingReasoning.isEmpty || oldValue.isEmpty {
                presentStreamingResponseImmediately(streamingResponse)
            } else if displayTask == nil {
                let generation = displayGeneration
                displayTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(80))
                    guard let self, !Task.isCancelled, self.displayGeneration == generation else { return }
                    self.displayTask = nil
                    self.publishStreamingResponse(self.streamingResponse)
                }
            }
        }
    }
    private let ownedStreamingMessage = NativeStreamingChatMessage()
    var streamingMessage: NativeStreamingChatMessage { rejoinedRun?.streamingMessage ?? ownedStreamingMessage }
    var displayedStreamingResponse: String { streamingMessage.text }
    private var ownedHasDisplayedStreamingResponse = false
    private(set) var hasDisplayedStreamingResponse: Bool {
        get { rejoinedRun?.hasDisplayedStreamingResponse ?? ownedHasDisplayedStreamingResponse }
        set { ownedHasDisplayedStreamingResponse = newValue }
    }
    @ObservationIgnored private var displayTask: Task<Void, Never>?
    @ObservationIgnored private var displayGeneration: UInt64 = 0

    private func presentStreamingResponseImmediately(_ response: String) {
        displayTask?.cancel()
        displayTask = nil
        displayGeneration &+= 1
        publishStreamingResponse(response)
    }

    private func publishStreamingResponse(_ response: String) {
        ChatStreamingPerformance.interval("Stream apply") {
            let content = NativeChatReasoningContent(response, reasoning: streamingReasoning, isStreaming: true,
                canContainUntaggedReasoning: activeProvider?.kind == .litellm &&
                    NativeLiteLLMQwenFamily.matching(activeProvider?.modelId) == .qwen38)
            let hasResponse = !content.answer.isEmpty || content.reasoning != nil
            if hasResponse && ownedStreamingMessage.startedAt == nil { ownedStreamingMessage.startedAt = Date() }
            if !hasResponse { ownedStreamingMessage.startedAt = nil }
            if ownedHasDisplayedStreamingResponse != hasResponse { ownedHasDisplayedStreamingResponse = hasResponse }
            ownedStreamingMessage.revision &+= 1
            ownedStreamingMessage.text = content.answer
            ownedStreamingMessage.reasoning = content.reasoning
        }
    }
    private(set) var state: State = .idle {
        didSet {
            if state != oldValue {
                contextProgress = nil
                waitingConnection = nil
                if case .running = state { ownedStreamingMessage.startedAt = Date() }
                switch state {
                case .preparing(let id), .running(let id):
                    if retainedContextAccounting?.requestID != id { retainedContextAccounting = nil }
                case .closed:
                    retainedContextAccounting = nil
                    subscriptionDispatchGroup = nil
                    subscriptionDispatchOwners.removeAll()
                default: break
                }
            }
            if state != oldValue {
                activeWorkspacePublication?.revoke()
                switch state {
                case .cancelling, .idle, .failed:
                    break // Retain display provenance; authority was revoked above.
                default: activeWorkspacePublication = nil
                }
            }
            // Accounting explains the context behind an answer the user is
            // looking at. Once an attempt has failed, been cancelled, or the pane
            // has closed, there is no such answer, and leaving the numbers up
            // implies an exchange that did not complete. Clearing here rather
            // than at each exit covers every path uniformly — configuration
            // failure and busy-thread rejection in `send()`, preflight failure,
            // branch-confirmation failure, terminal failure, and cancellation
            // (including cancellation that kept partial output).
            switch state {
            case .failed, .cancelling, .closed:
                contextAccounting = nil
                provisionalAccounting = nil
            case .idle, .preparing, .running, .branching:
                break
            }
            if let captured = browserCancellation {
                switch state {
                case .preparing(let id), .running(let id):
                    if id != captured.requestID { captured.binding.cancel(); browserCancellation = nil }
                default: captured.binding.cancel(); browserCancellation = nil
                }
            }
            if let captured = workspaceCancellation {
                switch state {
                case .preparing(let id), .running(let id), .cancelling(let id):
                    if id != captured.requestID { workspaceCancellation = nil }
                default: workspaceCancellation = nil
                }
            }
        }
    }
    @ObservationIgnored private var activeWorkspacePublication: NativeWorkspacePublicationFence?
    var displayedWorkspacePublication: NativeWorkspacePublicationFence? {
        if let rejoinedRun { return rejoinedRun.displayedWorkspacePublication }
        guard let publication = activeWorkspacePublication,
              ownsCommandOutput(publication.chatOutputOwner) else { return nil }
        return publication
    }

    /// The access store retains one bounded output. Its copied owner anchors
    /// that output to a completed message even after a later reply starts.
    func completedCommandOutputMessageID(for owner: NativeChatCommandOutputOwner?) -> UUID? {
        if let rejoinedRun { return rejoinedRun.completedCommandOutputMessageID(for: owner) }
        guard ownsCommandOutput(owner), let owner, let selectedThreadID,
              let execution = library?.thread(id: selectedThreadID)?.executions.first(where: {
                  $0.executionID == owner.requestID && $0.status == .complete
              }), let messageID = execution.assistantMessageID,
              transcriptItems.contains(where: {
                  guard case .message(let message, let metadata) = $0 else { return false }
                  return message.id == messageID && message.role == .assistant && metadata?.executionID == owner.requestID
              }) else { return nil }
        return messageID
    }

    /// A stopped or failed reply has a terminal row, not an assistant message.
    /// Resolve only its exact visible execution; retained output grants no authority.
    func interruptedCommandOutputExecutionID(for owner: NativeChatCommandOutputOwner?) -> String? {
        if let rejoinedRun { return rejoinedRun.interruptedCommandOutputExecutionID(for: owner) }
        guard ownsCommandOutput(owner), let owner, let selectedThreadID,
              library?.thread(id: selectedThreadID)?.executions.contains(where: {
                  $0.executionID == owner.requestID && ($0.status == .cancelled || $0.status == .error)
              }) == true,
              transcriptItems.contains(where: {
                  switch $0 {
                  case .terminal(let id, _): return id == owner.requestID
                  case .unfinished(let id, _): return id == .execution(owner.requestID)
                  default: return false
                  }
              }) else { return nil }
        return owner.requestID
    }

    private func ownsCommandOutput(_ owner: NativeChatCommandOutputOwner?) -> Bool {
        guard state != .closed, let owner else { return false }
        return owner.paneID == paneID && owner.threadID == selectedThreadID &&
            owner.selectionGeneration == selectionGeneration
    }
    @ObservationIgnored private var browserCancellation: (requestID: String, binding: NativeBrowserRunBinding)?
    @ObservationIgnored private var workspaceCancellation: (requestID: String, intent: NativeWorkspaceRunCancellationIntent)?
    private(set) var errorMessage: String?
    private(set) var errorIsContextLimit = false
    private(set) var contextLimitErrorByExecutionID: [String: String] = [:]
    private(set) var serverTruncationNotice: String?
    func dismissServerTruncationNotice() { serverTruncationNotice = nil }
    /// Reads the server-reported limit of the named connection in use, supplied by the workspace.
    @ObservationIgnored var saveOllamaReadback: (@MainActor (NativeOllamaContextReadback, NativeRuntimeGenerateRequest) -> Void)?
    @ObservationIgnored var quietNamedServerLimitRefresh: (@MainActor (UUID, String) async -> Int?)?
    /// Number of quiet reads started by chat runs (test observation only).
    private(set) var quietNamedServerLimitReadCount = 0

    /// Starts an unawaited read for the named connection in use. Never delays or blocks sending.
    func startQuietNamedServerLimitRead(provider: NativeLocalModelProvider, sentEstimatedTokens: Int) {
        guard !provider.kind.isSubscription, let route = provider.namedReplyRoute,
              let refresh = quietNamedServerLimitRefresh else { return }
        quietNamedServerLimitReadCount += 1
        let connectionID = route.connectionID
        let modelID = provider.modelId
        Task { @MainActor [weak self] in
            let reported = await refresh(connectionID, modelID)
            if provider.kind != .ollama {
                self?.reportQuietServerTruncationIfNeeded(sentEstimatedTokens: sentEstimatedTokens,
                                                          reportedLimit: reported, modelName: modelID)
            }
        }
    }

    private func refreshServerLimitAfterReply(_ request: NativeRuntimeGenerateRequest, prepared: NativePreparedRuntimeRun?) {
        let snapshot = prepared?.contextAccountingSnapshot()
        let estimatedInput = snapshot?.estimatedInputTokens ?? engineEstimatedInputTokens
            ?? Self.estimatedSentTokens(prompt: request.prompt, history: request.history)
        if let readback = snapshot?.ollamaContext {
            saveOllamaReadback?(readback, request)
            reportQuietServerTruncationIfNeeded(sentEstimatedTokens: estimatedInput,
                reportedLimit: readback.activeTokens, modelName: request.provider.modelId, askedTokens: readback.requestedTokens)
        }
        // Refresh the Settings row too. Only an authenticated reply receipt
        // knows the Ollama window actually requested for this turn.
        startQuietNamedServerLimitRead(provider: request.provider, sentEstimatedTokens: estimatedInput)
    }

    /// Size of the real request the engine sent (instructions and tools included), when the engine reported it.
    var engineEstimatedInputTokens: Int? {
        if let engine = retainedContextAccounting?.estimatedInputTokens, engine > 0 { return engine }
        let values = (retainedContextAccounting?.charges ?? []).compactMap(\.estimatedInputTokens).filter { $0 > 0 }
        return values.max()
    }
    static func estimatedSentTokens(prompt: String, history: [NativeChatHistoryMessage]) -> Int {
        var bytes = prompt.utf8.count
        for message in history { bytes += message.content.utf8.count }
        return max(1, (bytes + 3) / 4)
    }

    func reportQuietServerTruncationIfNeeded(sentEstimatedTokens: Int, reportedLimit: Int?, modelName: String, askedTokens: Int? = nil) {
        guard let reportedLimit else { return }
        if let notice = NativeModelContextCapacity.truncationNotice(
            sentEstimatedTokens: sentEstimatedTokens,
            reportedLimit: reportedLimit,
            modelName: modelName
        ) {
            serverTruncationNotice = notice
        } else if let askedTokens,
                  let notice = NativeModelContextCapacity.smallerThanRequestedNotice(
                    askedTokens: askedTokens,
                    reportedLimit: reportedLimit,
                    modelName: modelName
                  ) {
            serverTruncationNotice = notice
        }
    }
    private(set) var providerCapabilityNotice: String?
    private var ownedActiveProvider: NativeLocalModelProvider?
    private(set) var activeProvider: NativeLocalModelProvider? {
        get { rejoinedRun?.activeProvider ?? ownedActiveProvider }
        set { ownedActiveProvider = newValue }
    }
    private var ownedToolActivity: String?
    private(set) var toolActivity: String? {
        get { rejoinedRun?.toolActivity ?? ownedToolActivity }
        set { ownedToolActivity = newValue }
    }
    /// What the last local send actually put in front of the model. This is
    /// observation only: it confers no authority and is never read back as input.
    private var ownedContextAccounting: NativeChatContextAccounting?
    private(set) var contextAccounting: NativeChatContextAccounting? {
        get { rejoinedRun?.contextAccounting ?? ownedContextAccounting }
        set { ownedContextAccounting = newValue }
    }
    private static func activityLabel(tool: String, path: String) -> String {
        let address = tool.hasPrefix("browser_") ? URL(string: path) : nil
        return ChatToolDisplayText.activity(tool, path: path, webHost: address?.host)
    }

    private var waitingConnection: NativeLocalProviderKind?
    var connectionQueueMessage: String? {
        if let rejoinedRun { return rejoinedRun.connectionQueueMessage }
        guard let waitingConnection else { return nil }
        let name = waitingConnection == .codex ? "ChatGPT" : waitingConnection.displayName
        return "Waiting for another \(name) chat…"
    }
    private var ownedContextProgress: NativeRuntimeContextProgress?
    private(set) var contextProgress: NativeRuntimeContextProgress? {
        get { rejoinedRun?.contextProgress ?? ownedContextProgress }
        set { ownedContextProgress = newValue }
    }
    /// Exact-run observed usage survives a failed/cancelled answer. It is never
    /// fed back to the model or treated as permission or a cleanup certificate.
    private var ownedRetainedContextAccounting: NativeRuntimeContextAccountingSnapshot?
    private(set) var retainedContextAccounting: NativeRuntimeContextAccountingSnapshot? {
        get { rejoinedRun?.retainedContextAccounting ?? ownedRetainedContextAccounting }
        set { ownedRetainedContextAccounting = newValue }
    }
    private(set) var subscriptionDispatchGroup: NativeSubscriptionDispatchGroup?
    @ObservationIgnored private var subscriptionDispatchOwners: [NativeChatRunOwner: (groupID: UUID, identity: NativeSubscriptionDispatchIdentity)] = [:]
    @ObservationIgnored private(set) var isPublishingBranchSelection = false
    private(set) var selectedThreadID: UUID? {
        didSet {
            if selectedThreadID != oldValue {
                queuedSendMessage = nil
                retryLinks.removeAll()
                rawTranscriptItems.removeAll()
                folderHydrationTask?.cancel()
                folderHydrationTask = nil
                folderHydrationID = nil
                folderHydratedThreadID = nil
                clearProjectChatContext()
                presentStreamingResponseImmediately("")
                if selectedThreadID != nil { unavailableComposerThreadID = nil }
                resetArchivePaging()
                contextProgress = nil
                retainedContextAccounting = nil
                subscriptionDispatchGroup = nil
                subscriptionDispatchOwners.removeAll()
                // Activity belongs to the previously selected conversation.
                // Never show it beside a different chat's cleanup state.
                toolActivity = nil
                // Accounting describes one send in one conversation. Clearing it
                // here rather than in `select(threadID:)` covers every path that
                // changes the selection — committed branches and library
                // refreshes assign this property directly — so another thread's
                // context pressure can never be attributed to this one.
                contextAccounting = nil
                provisionalAccounting = nil
                activeWorkspacePublication?.revoke()
                if let selectionDidChange { if !presentationIsDetached { selectionDidChange() } }
                else if let unsent = unsentPrompt, unsent.owner.threadID == oldValue,
                        draftRevision == unsent.revision, draftValue.utf8.elementsEqual(unsent.prompt.utf8) {
                    // A legacy pane has no per-chat backing store. Preserve
                    // unrelated typing, but never retarget its captured Send.
                    restoreComposerDraft("", revision: UUID())
                }
            }
        }
    }
    /// Selection can be invalidated before a delete transaction commits. Keep
    /// that inert provenance distinct from an explicit fresh-composer selection.
    private(set) var unavailableComposerThreadID: UUID?
    private(set) var selectionGeneration: UInt64 = 0 {
        didSet {
            if selectionGeneration != oldValue {
                queuedSendMessage = nil
                clearProjectChatContext()
                composerAttachments = []
                retryableAttachments = nil
                activeWorkspacePublication?.revoke()
            }
        }
    }

    let extensionApproval = NativeExtensionApproval()
    @ObservationIgnored var currentExtensionApprovalMode: @MainActor () -> NativeAgentApprovalMode? = { nil }
    var standaloneExtensions: NativeExtensionsStore?
    var sideExtensionProject: NativeChatProjectReference?
    var extensions: NativeExtensionsStore? { library?.extensions ?? standaloneExtensions }
    var threadProject: NativeChatProjectReference? {
        selectedThreadID.flatMap { library?.thread(id: $0)?.project }
    }

    private func extensionBinding(for project: NativeChatProjectReference?, requestID: String,
                                  configuration: NativeModelConfiguration, owner: NativeChatRunOwner? = nil,
                                  prompt: String, skills: [NativeSentSkill] = [])
        throws -> NativeExtensionRunBinding? {
        guard linkedPhoneRunIsCurrent == nil else { return nil }
        let generation = owner?.selectionGeneration ?? selectionGeneration
        let library = library
        let approvalMode = currentExtensionApprovalMode()
        let sent = skills + alwaysSkills(project, configuration: configuration, picked: skills)
        let listed = listedSkills(project, configuration: configuration, picked: skills)
        let room = Self.promptRoom(configuration).map { room in
            max(0, room - prompt.utf8.count - sent.reduce(0) { $0 + $1.byteCount } - listed.reduce(0) { $0 + $1.listedByteCount })
        }
        let observeSideOutcome: (@MainActor @Sendable (NativeExtensionToolCall, NativeChatToolOutcome?) -> Void)?
        if owner == nil, sideChatSeed != nil {
            observeSideOutcome = { [weak self] call, outcome in
                guard let self, self.selectionGeneration == generation,
                      self.state == .running(requestID: requestID) else { return }
                self.observeSideTool(call, outcome: outcome, requestID: requestID)
            }
        } else { observeSideOutcome = nil }
        return try extensions?.binding(project: project, provider: configuration.provider.kind,
            allowsTools: configuration.admitsModelTools && (library?.supportsToolHistory ?? true),
            approvalMode: approvalMode, picked: skills, skillRoom: room,
            library: library, owner: owner, observeStandaloneOutcome: observeSideOutcome, approve: { [weak self] request in
                await self?.extensionApproval.review(request) ?? false
            }, isCurrent: { [weak self] in
                guard let self, self.selectionGeneration == generation,
                      self.state == .running(requestID: requestID),
                      self.currentExtensionApprovalMode() == approvalMode else { return false }
                if let owner, let library {
                    return self.isCurrent(owner, library: library) && self.threadProject == project
                }
                return self.sideExtensionProject == project
            })
    }

    var standaloneRunHistory: NativeAgentRunHistoryLedger?
    var standaloneModelUsage: NativeModelUsageStore?
    @ObservationIgnored var standaloneModelUsageIsEnabled: @MainActor () -> Bool = { true }
    var modelUsage: NativeModelUsageStore? {
        library?.modelUsage ?? (standaloneModelUsageIsEnabled() ? standaloneModelUsage : nil)
    }
    var modelUsageLimitReached: Bool { modelUsage?.status == .blocked }

    private var ownQueuedSendMessage: String?
    var queuedSendMessage: String? {
        get { rejoinedRun?.queuedSendMessage ?? ownQueuedSendMessage }
        set { ownQueuedSendMessage = newValue }
    }

    private var isWaitingForConnection = false
    @ObservationIgnored private var stopConnectionWait: (@MainActor () -> Void)?
    var isPreparingChatSend: Bool {
        if isWaitingForConnection { return true }
        // Read the observable state before the task-private preparation references.
        switch state {
        case .preparing, .cancelling:
            return archiveSendPreparation?.validatesTargetIntent == true || memoryPreparation?.manual == false
        default: return false
        }
    }

    func beginConnectionWait(cancel: @escaping @MainActor () -> Void) {
        isWaitingForConnection = true
        stopConnectionWait = cancel
    }

    func endConnectionWait() {
        isWaitingForConnection = false
        stopConnectionWait = nil
    }

    func finishConnectionWait(threadID: UUID?) {
        endConnectionWait()
        releaseSendPreparation(threadID: threadID)
    }

    private func releaseSendPreparation(threadID: UUID?) {
        guard let threadID, !isPreparingChatSend else { return }
        library?.releaseBackgroundSendPreparation(self, threadID: threadID)
    }

    func resumeSendPreparationPresentation() {
        presentationIsDetached = false
    }

    private var canKeepQueuedComposerInput: Bool {
        guard hasComposerInput, state != .closed, !modelUsageLimitReached, folderThreadIsHydrated,
              let library, library.canMutate, let selectedThreadID,
              !library.archivedChatIDs.contains(selectedThreadID),
              errorMessage != NativeChatLibraryServiceError.terminalPersistenceFailed.localizedDescription,
              fileAssistance?.contextPresentation == nil, !memoryToolsEnabled else { return false }
        return true
    }

    /// A live follow-up belongs to one already admitted reply. Its successful
    /// completion is required before sending the next draft.
    var executionForQueuedFollowup: String? {
        guard canKeepQueuedComposerInput, case .running = presentationState,
              let selectedThreadID, let execution = library?.thread(id: selectedThreadID)?.executions.last,
              execution.status == .running else { return nil }
        return execution.executionID
    }

    var canQueueSendAfterCleanup: Bool {
        guard canKeepQueuedComposerInput, let library, let selectedThreadID else { return false }
        switch presentationState {
        case .cancelling: return library.runtimeCleanupState(threadID: selectedThreadID) == .pending
        case .idle, .failed: return !isRunning && library.runtimeCleanupState(threadID: selectedThreadID) == .pending
        default: return false
        }
    }

    @ObservationIgnored var projectSendBlock: @MainActor () -> String? = { nil }
    @ObservationIgnored var linkedPhoneIsProjectless = false
    @ObservationIgnored var linkedPhoneRunIsCurrent: (@MainActor () -> Bool)?
    @ObservationIgnored var linkedPhoneStopRequested: (@MainActor () -> Void)?
    @ObservationIgnored private var recoveredProjectPrompt: (threadID: UUID, promptID: UUID, revision: UUID)?

    func requireProjectSendAccess() throws {
        guard linkedPhoneRunIsCurrent?() != false else { throw NativeRuntimeError.cancelled }
        if linkedPhoneIsProjectless {
            guard let thread = selectedThreadID.flatMap({ library?.thread(id: $0) }), thread.project == nil,
                  fileAssistance?.contextPresentation == nil, composerAttachments.isEmpty else {
                throw NativeRuntimeError.cancelled
            }
        }
        if let message = projectSendBlock() { throw NativeChatProjectSendError(message: message) }
    }

    var canSend: Bool {
        hasComposerInput && projectSendBlock() == nil && localImageAttachmentNotice == nil &&
        !isRunning && state != .closed && !modelUsageLimitReached && hasAdmittedChatContext && folderThreadIsHydrated
    }

    var canLoadEarlierArchiveHistory: Bool {
        state != .closed && selectedThreadID != nil && hasEarlierArchiveHistory &&
            !isLoadingEarlierArchiveHistory &&
            (archiveHistoryErrorMessage == nil || archiveHistoryRetryAvailable) &&
            archivePager?.supportsReadOnlyArchivePaging == true
    }

    var showsArchiveHistoryPaging: Bool {
        selectedThreadID != nil &&
            (archiveHistoryErrorMessage != nil ||
                (hasEarlierArchiveHistory && archivePager?.supportsReadOnlyArchivePaging == true))
    }

    private var hasAdmittedChatContext: Bool {
        _ = standaloneCleanupRevision
        guard standaloneRun?.blockingCleanupState == nil else { return false }
        guard let library else { return !requiresDurableLibrary }
        guard let selectedThreadID else { return false }
        return library.canStartRun(threadID: selectedThreadID)
    }

    var folderThreadIsHydrated: Bool {
        library?.usesFolderStorage != true || folderHydratedThreadID == selectedThreadID
    }

    func waitForFolderHydration() async {
        await folderHydrationTask?.value
    }

    private var rejoinedRun: NativeChatPaneStore? {
        guard let selectedThreadID, let source = library?.runPresentation(threadID: selectedThreadID),
              source !== self else { return nil }
        return source
    }

    var presentationState: State { rejoinedRun?.state ?? state }

    var isRunning: Bool {
        if let rejoinedRun { return rejoinedRun.isPreparingChatSend || rejoinedRun.isRunning }
        if isWaitingForConnection || pendingStopID != nil { return true }
        return switch state {
        case .preparing, .running, .cancelling, .branching: true
        default: false
        }
    }

    /// Completion and physical cleanup are separate. Reading the library's
    /// observable revision also clears this presentation when the exact owner
    /// settles. It is presentation only and never changes cleanup admission.
    var runtimeCleanupPresentation: NativeChatRuntimeCleanupPresentation? {
        _ = standaloneCleanupRevision
        guard !isRunning, state != .closed else { return nil }
        // A failed reply and unsettled native work can coexist. Keep both in
        // the single notice, including an actual failure to save the reply.
        if let cleanup = standaloneRun?.blockingCleanupState {
            return .init(state: cleanup, lastToolActivity: toolActivity, failureMessage: errorMessage)
        }
        guard let selectedThreadID, let library else { return nil }
        guard let cleanup = library.runtimeCleanupState(threadID: selectedThreadID), cleanup != .settled else { return nil }
        return .init(state: cleanup, lastToolActivity: toolActivity, failureMessage: errorMessage)
    }

    var runtimeCleanupMessage: String? {
        // Keep the existing admission reason separate from the combined visual notice.
        guard errorMessage != NativeChatLibraryServiceError.terminalPersistenceFailed.localizedDescription else { return nil }
        return runtimeCleanupPresentation?.cleanupDetail
    }

    var isRetryLastResponseAvailable: Bool {
        if sideChatSeed != nil { return sideChatFailedPrompt != nil }
        guard let library, let selectedThreadID, let thread = library.thread(id: selectedThreadID) else { return false }
        return lastRetryPrompt(in: thread) != nil
    }

    private func lastRetryPrompt(in thread: NativeChatThreadRecord) -> NativeChatMessageRecord? {
        guard let last = thread.messages.last else { return nil }
        if last.role == .user { return last }
        return retryPrompt(for: last.id, in: thread)
    }

    private func retryPrompt(for replyID: UUID, in thread: NativeChatThreadRecord) -> NativeChatMessageRecord? {
        if let execution = thread.executions.first(where: { $0.assistantMessageID == replyID }) {
            return thread.messages.first { $0.id == execution.userMessageID }
        }
        guard let index = thread.messages.firstIndex(where: { $0.id == replyID && $0.role == .assistant }),
              index > 0, thread.messages[index - 1].role == .user else { return nil }
        return thread.messages[index - 1]
    }

    @ObservationIgnored var queueRetryAfterCleanup: (@MainActor (UUID?) -> Void)?
    @ObservationIgnored var localSendAccepted: (@MainActor () -> Void)?

    /// Stop can finish presentation before the exact runtime owner has settled.
    /// A queue is intent only; the workspace rechecks all authority at dispatch.
    var canQueueRetryAfterCleanup: Bool {
        guard queueRetryAfterCleanup != nil, draft.isEmpty, composerAttachments.isEmpty,
              fileAssistance?.contextPresentation == nil, !memoryToolsEnabled,
              projectSendBlock() == nil, !modelUsageLimitReached, state != .closed,
              folderThreadIsHydrated, let library, library.canMutate, let selectedThreadID,
              !library.archivedChatIDs.contains(selectedThreadID),
              errorMessage != NativeChatLibraryServiceError.terminalPersistenceFailed.localizedDescription,
              library.runtimeCleanupState(threadID: selectedThreadID) != .ownershipUnknown else { return false }
        switch presentationState {
        case .cancelling: return true
        case .idle, .failed: return library.runtimeCleanupState(threadID: selectedThreadID) == .pending
        default: return false
        }
    }

    func retryPromptID(replyID: UUID? = nil) -> UUID? {
        guard let library, let selectedThreadID, let thread = library.thread(id: selectedThreadID) else { return nil }
        return replyID.flatMap { retryPrompt(for: $0, in: thread) }?.id ??
            (replyID == nil ? lastRetryPrompt(in: thread)?.id : nil)
    }

    var canRetryLastResponse: Bool {
        guard !modelUsageLimitReached, projectSendBlock() == nil, isRetryLastResponseAvailable else { return false }
        if canQueueRetryAfterCleanup { return true }
        if sideChatSeed != nil { return !isRunning && state != .closed && standaloneRun == nil }
        guard canBeginBranch, let library, let selectedThreadID else { return false }
        return library.canStartRun(threadID: selectedThreadID)
    }

    var canContinueInterruptedResponse: Bool {
        guard draft.isEmpty, composerAttachments.isEmpty, !isRunning, state != .closed, projectSendBlock() == nil,
              let library, let selectedThreadID, let thread = library.thread(id: selectedThreadID),
              let execution = thread.executions.last,
              (execution.status == .interrupted ||
               (execution.status == .error && execution.failureCode == .providerOutputIncomplete)),
              thread.messages.last?.id == execution.userMessageID,
              thread.responseStates.contains(where: { $0.executionID == execution.executionID && !$0.content.isEmpty })
        else { return false }
        return hasAdmittedChatContext && folderThreadIsHydrated
    }

    @discardableResult
    func continueInterruptedResponse() -> Bool {
        guard canContinueInterruptedResponse else { return false }
        draft = "Continue"
        return send()
    }

    func offersRetry(replyID: UUID) -> Bool {
        guard let library, let threadID = selectedThreadID, let thread = library.thread(id: threadID) else { return false }
        if let prompt = retryPrompt(for: replyID, in: thread) {
            return thread.retryPrompt(id: prompt.id,
                allowingComposerAttachments: attachmentRetry(for: prompt, threadID: thread.id) != nil) != nil &&
                !thread.messages.contains { $0.retryPredecessorID == prompt.id }
        }
        return library.hasEarlierArchivedHistory(threadID: threadID) && transcriptItems.contains {
            if case .message(let message, _) = $0 { return message.id == replyID && message.role == .assistant }
            return false
        }
    }

    func canRetry(replyID: UUID) -> Bool {
        guard linkedPhoneRunIsCurrent == nil else { return false }
        guard !modelUsageLimitReached, projectSendBlock() == nil,
              (canBeginBranch || canQueueRetryAfterCleanup), archiveBranchCapture == nil, offersRetry(replyID: replyID),
              let threadID = selectedThreadID else { return false }
        return canQueueRetryAfterCleanup || library?.canStartRun(threadID: threadID) == true
    }

    func requestRetry(replyID: UUID, threadID: UUID, generation: UInt64) {
        guard selectedThreadID == threadID, selectionGeneration == generation,
              canRetry(replyID: replyID), let library, let source = library.thread(id: threadID),
              branchInputAdmission(.request) else { return }
        if canQueueRetryAfterCleanup { queueRetryAfterCleanup?(replyID); return }
        if let prompt = retryPrompt(for: replyID, in: source) {
            requestSameChatRetry(source: source, prompt: prompt)
            return
        }
        let token = UUID()
        archiveBranchCapture = (token, threadID)
        Task { [weak self, library] in
            guard let self else { return }
            defer { if archiveBranchCapture?.id == token { archiveBranchCapture = nil } }
            do {
                let prompt = try await library.captureSameChatRetryPrompt(threadID: threadID, revision: source.revision, replyID: replyID)
                guard archiveBranchCapture?.id == token, self.library === library,
                      selectedThreadID == threadID, selectionGeneration == generation,
                      library.thread(id: threadID) == source, canBeginBranch else { return }
                requestSameChatRetry(source: source, prompt: prompt, archived: true)
            } catch {
                if archiveBranchCapture?.id == token { errorMessage = Self.message(error) }
            }
        }
    }

    func canEditAndBranch(messageID: UUID) -> Bool {
        guard canBeginBranch, let library, let selectedThreadID else { return false }
        return library.canEdit(threadID: selectedThreadID, messageID: messageID)
    }

    @ObservationIgnored private var runtime: any NativeChatRuntime
    @ObservationIgnored private let provider: NativeLocalModelProvider
    @ObservationIgnored private let branchInputAdmission: @MainActor (NativeChatBranchInputPhase) -> Bool
    @ObservationIgnored private let configuration: (@MainActor () throws -> NativeModelConfiguration)?
    @ObservationIgnored private let configurationForObservation: (@MainActor () throws -> NativeModelConfiguration)?
    @ObservationIgnored private let invalidateContextProof: @MainActor (NativeModelConfiguration) async throws -> Bool
    @ObservationIgnored private let prepareBranchSelection: (@MainActor () throws -> (@MainActor (UUID) throws -> Void))?
    @ObservationIgnored var prepareBranchProjectAccess: (@MainActor () -> (@MainActor (UUID) async -> Void))?
    @ObservationIgnored private let browserBinding: (@MainActor () throws -> NativeBrowserSendTarget?)?
    @ObservationIgnored private let browserOpening: (@MainActor (String, NativeBrowserSendTarget?) -> NativeBrowserSendTarget?)?
    let browserNavigationReview = NativeBrowserNavigationReview()
    @ObservationIgnored private let browserPanePresent: @MainActor () -> Bool
    @ObservationIgnored private let workspaceBinding: (@MainActor () throws -> NativeWorkspaceRunBinding?)?
    @ObservationIgnored private let claudeAgentFallback: (@MainActor (UUID?, UInt64) -> Void)?
    @ObservationIgnored private var pendingClaudeAgentFallback: NativeChatRunOwner?
    @ObservationIgnored private let requiresDurableLibrary: Bool
    @ObservationIgnored private let contextPlanner: any NativeChatContextPlanning
    /// Accounting for a run that has been dispatched but has not yet proven it
    /// reached the runtime. Held privately, keyed to the owning run, and promoted
    /// to the published `contextAccounting` only when a real runtime event
    /// arrives for that same run.
    @ObservationIgnored private var provisionalAccounting: (owner: NativeChatRunOwner,
                                                            accounting: NativeChatContextAccounting)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private weak var library: NativeChatLibraryService?
    private(set) var memoryCitations: [UUID: NativeMemoryCitationReceipt] = [:]
    private var memoryEnabledThreads = Set<UUID>()
    private var memoryDestinations: [UUID: String] = [:]
    private var memoryDestinationScopes: [UUID: (vaultID: UUID, workspaceKey: String)] = [:]
    private var memoryWorkspaces: [UUID: (key: String, vaultID: UUID)] = [:]
    var memoryToolsEnabled: Bool { selectedThreadID.map(memoryEnabledThreads.contains) ?? false }
    var memoryDestination: String? { selectedThreadID.flatMap { memoryDestinations[$0] } }

    func setMemoryToolsEnabled(_ enabled: Bool) {
        guard !isRunning, let selectedThreadID else { return }
        if enabled { memoryEnabledThreads.insert(selectedThreadID) }
        else { memoryEnabledThreads.remove(selectedThreadID) }
    }

    func setMemoryDestination(_ destination: String?) {
        guard !isRunning, let selectedThreadID,
              destination == nil || NativeMemoryToolLimits.validPath(destination!, markdown: false) else { return }
        memoryDestinations[selectedThreadID] = destination
        memoryDestinationScopes[selectedThreadID] = nil
    }

    func setMemoryDestination(_ destination: String?, vaultID: UUID, workspaceKey: String) {
        guard !isRunning, let selectedThreadID, let library,
              composerMemoryVaultAccess.grant(library.ownerID)?.id == vaultID,
              (memoryWorkspace(vaultID: vaultID) ?? "") == workspaceKey,
              destination == nil || NativeMemoryToolLimits.validPath(destination!, markdown: false) else { return }
        setMemoryDestination(destination)
        if destination != nil { memoryDestinationScopes[selectedThreadID] = (vaultID, workspaceKey) }
    }

    func requireCurrentMemoryDestination(vaultID: UUID) throws {
        if let selectedThreadID, let scope = memoryDestinationScopes[selectedThreadID],
           scope.vaultID != vaultID || scope.workspaceKey != (memoryWorkspace(vaultID: vaultID) ?? "") {
            throw NativeRuntimeError.invalidRequest("Choose the Memory write destination again after changing its vault or workspace.")
        }
    }

    func memoryWorkspace(vaultID: UUID?) -> String? {
        guard let selectedThreadID, let choice = memoryWorkspaces[selectedThreadID],
              choice.vaultID == vaultID else { return nil }
        return choice.key
    }

    func setMemoryWorkspace(_ key: String?, vaultID: UUID) {
        guard !isRunning, let selectedThreadID else { return }
        if let key {
            guard NativeMemoryVault.validWorkspaceKey(key[...]) else { return }
            memoryWorkspaces[selectedThreadID] = (key, vaultID)
        } else { memoryWorkspaces[selectedThreadID] = nil }
    }

    private func memoryBindingForSend(workspace: NativeWorkspaceRunBinding?, browser: NativeBrowserSendTarget?,
                                      fileAssistance: NativeFileAssistanceStore.RunLease?) throws -> NativeMemoryRunBinding? {
        guard linkedPhoneRunIsCurrent == nil, memoryToolsEnabled else { return nil }
        guard workspace == nil, browser == nil, fileAssistance == nil, let library,
              let record = composerMemoryVaultAccess.grant(library.ownerID) else {
            throw NativeRuntimeError.invalidRequest("Memory tools need a selected vault and a chat without project, browser or file access.")
        }
        try requireCurrentMemoryDestination(vaultID: record.id)
        return try NativeMemoryRunBinding(profile: library.ownerID, record: record, destination: memoryDestination,
                                          workspaceKey: memoryWorkspace(vaultID: record.id) ?? "",
                                          access: composerMemoryVaultAccess)
    }
    @ObservationIgnored private weak var archivePager: (any NativeChatArchivePaging)?
    @ObservationIgnored private let archivePagerFollowsLibrary: Bool
    @ObservationIgnored private var archivePagingTask: Task<Void, Never>?
    @ObservationIgnored private var folderHydrationTask: Task<Void, Never>?
    @ObservationIgnored private var folderHydrationID: UUID?
    private var folderHydratedThreadID: UUID?
    @ObservationIgnored private var archivePagingRequestID: UUID?
    @ObservationIgnored private var archiveCursor: NativeChatLogicalHistoryPageCursor?
    @ObservationIgnored private var archiveTailIsResolved = false
    @ObservationIgnored private var archivedTranscriptItems: [NativeChatTranscriptItem] = []
    @ObservationIgnored private var runOwner: NativeChatRunOwner?
    /// The raw prompt of the latest durable send. Once its Stop completes
    /// it waits for the library to release that exact owner, then is restored
    /// only if the start provably never committed; see `restoreUnsentPrompt`.
    @ObservationIgnored private var unsentPrompt:
        (owner: NativeChatRunOwner, prompt: String, revision: UUID, userMessageID: UUID, stopped: Bool)?
    @ObservationIgnored private var preparedRun: (owner: NativeChatRunOwner, handle: NativePreparedRuntimeRun)?
    @ObservationIgnored private var standaloneRun: NativeStandaloneRuntimeRun?
    private var standaloneCleanupRevision: UInt64 = 0
    @ObservationIgnored private let sideChatSeed: [NativeChatHistoryMessage]?
    @ObservationIgnored private let sideChatRoute: (@MainActor () throws -> (NativeModelConfiguration, any NativeChatRuntime))?
    private var sideChatFailedPrompt: NativeChatPaneMessage?
    private var sideChatFailedAttempt: ChatPreviousAttemptPresentation?
    @ObservationIgnored private var sideChatFailedPicks: [NativeSkillPick] = []
    /// A side chat saves nothing, so the skills of its replies are kept here.
    private(set) var sideChatSkillUses: [UUID: [NativeSkillUse]] = [:]
    func sideChatMayHoldSkillDraft(_ messageID: UUID) -> Bool {
        sideChatSkillUses[messageID]?.contains(where: \.isCreator) == true
    }
    private var sideChatAttemptsByPrompt: [UUID: [ChatPreviousAttemptPresentation]] = [:]
    @ObservationIgnored private var sideChatToolOutcomes: [NativeChatToolRecord] = []

    func sideChatPreviousAttempts(for promptID: UUID) -> [ChatPreviousAttemptPresentation] {
        sideChatAttemptsByPrompt[promptID] ?? []
    }

    func sideChatMessagesForKeeping() throws -> [NativeChatMessageRecord] {
        var records: [NativeChatMessageRecord] = []
        for message in messages {
            var predecessor: UUID?
            for attempt in sideChatPreviousAttempts(for: message.id) {
                records.append(try .init(id: attempt.id, role: .user, content: message.content,
                    previousAttemptMessageID: predecessor))
                // Keep the attempted answer and its reasoning in separate fields.
                let tools = attempt.tools.map { "\($0.toolLabel) · \($0.record.outcome?.status.rawValue ?? "unknown")" }
                    .joined(separator: "\n")
                let saved = [attempt.text, tools.isEmpty ? nil : tools]
                    .compactMap { $0 }.joined(separator: "\n\n")
                records.append(try .init(role: .assistant, content: saved.isEmpty ? attempt.status : saved,
                    reasoning: attempt.reasoning))
                predecessor = attempt.id
            }
            records.append(try .init(id: message.id, role: message.role == .user ? .user : .assistant,
                content: message.content, reasoning: message.reasoning, previousAttemptMessageID: predecessor))
        }
        return records
    }

    private func retrySideChat(skills: [NativeSkillPick]? = nil) {
        guard let original = sideChatFailedPrompt, messages.last?.id == original.id,
              draft.isEmpty, composerAttachments.isEmpty, fileAssistance?.contextPresentation == nil else {
            errorMessage = "Your draft and attached context are kept. Clear them before retrying this request."
            return
        }
        let picks = skills ?? sideChatFailedPicks
        let kept = picks.filter { extensions?.pickable($0) != nil }
        guard kept == picks else {
            missingSkillRetry = .init(names: picks.filter { !kept.contains($0) }.map(\.name), kept: kept,
                                      promptID: original.id, archivedPrompt: nil)
            return
        }
        let composerPicks = skillPicks
        draft = original.content
        skillPicks = picks
        if !send(timeout: nil, replacingSidePrompt: original) { draft = "" }
        skillPicks = composerPicks
    }

    private func retainSideChatFailure(_ prompt: NativeChatPaneMessage, picks: [NativeSkillPick]) {
        guard sideChatSeed != nil else { return }
        sideChatFailedPrompt = prompt
        sideChatFailedPicks = picks
        let visible = streamingMessage
        sideChatFailedAttempt = .init(id: prompt.id, status: "Failed",
            text: visible.text.isEmpty ? nil : visible.text,
            reasoning: visible.reasoning,
            tools: sideChatToolOutcomes.filter { !$0.isSkillUse }.map { .init(record: $0, executionStatus: .error) }, commandsRan: false)
    }

    private func observeSideTool(_ call: NativeExtensionToolCall, outcome: NativeChatToolOutcome?, requestID: String) {
        if let index = sideChatToolOutcomes.firstIndex(where: { $0.callID == call.callID }) {
            if let outcome, let updated = try? sideChatToolOutcomes[index].recording(outcome: outcome) {
                sideChatToolOutcomes[index] = updated
            }
            return
        }
        guard sideChatToolOutcomes.count < 64,
              let requestedAt = outcome?.observedAtMilliseconds ?? (try? NativeChatMessageRecord.milliseconds(Date())),
              let record = try? NativeChatToolRecord(executionID: requestID, callID: call.callID,
                sequence: sideChatToolOutcomes.count + 1, toolName: call.toolName,
                relativePath: NativeSkillUse.requestedName(call),
                requestedAtMilliseconds: requestedAt, outcome: outcome) else { return }
        sideChatToolOutcomes.append(record)
    }
    var sideChatCanKeep: Bool {
        _ = standaloneCleanupRevision
        return sideChatSeed != nil && !isRunning && standaloneRun == nil &&
            draft.isEmpty && !messages.isEmpty
    }

    var sideChatRuntimeOwner: NativeStandaloneRuntimeRun? {
        _ = standaloneCleanupRevision
        return sideChatSeed == nil ? nil : standaloneRun
    }
    @ObservationIgnored private var branchOperationOwner: NativeChatBranchOperationOwner?
    @ObservationIgnored private var branchTask: Task<Void, Never>?
    @ObservationIgnored private var memoryPreparation: MemoryPreparation?
    @ObservationIgnored private var memoryTask: Task<Void, Never>?
    @ObservationIgnored private var archiveSendPreparation: ArchiveSendPreparation?
    @ObservationIgnored var inputBlockWillBegin: @MainActor () -> Void = {}
    private var branchConfirmations: [UUID: NativeChatPaneBranchConfirmation] = [:] {
        willSet { if !newValue.isEmpty { inputBlockWillBegin() } }
    }
    @ObservationIgnored private var archiveBranchCapture: (id: UUID, threadID: UUID)?
    /// Presentation may be hidden only after the owning branch/edit review ends.
    var hasPendingBranchConfirmation: Bool { !branchConfirmations.isEmpty }
    func hasPendingBranchConfirmation(excluding confirmationID: UUID?) -> Bool {
        guard let confirmationID else { return hasPendingBranchConfirmation }
        return branchConfirmations.keys.contains { $0 != confirmationID }
    }
    @ObservationIgnored private var invalidationTasks: [UUID: PendingInvalidation] = [:]
    private var pendingStopID: UUID?
    private var userStoppedStandaloneRequestID: String?
    @ObservationIgnored private let draftAdmission: @MainActor (String) -> Bool
    @ObservationIgnored private let draftDidChange: @MainActor (String) -> Void
    @ObservationIgnored private let prepareComposerSubmission: @MainActor (ComposerSubmission) async throws -> Void
    @ObservationIgnored private let commitComposerSubmission: @MainActor (ComposerSubmission) -> Void
    @ObservationIgnored private let selectionDidChange: (@MainActor () -> Void)?
    @ObservationIgnored private var initialSelection: NativeChatInitialSelection?
    @ObservationIgnored private let subscriptionPreparationTimeout: Duration

    init(paneID: UUID, runtime: any NativeChatRuntime, provider: NativeLocalModelProvider,
         branchInputAdmission: @escaping @MainActor (NativeChatBranchInputPhase) -> Bool = { _ in true },
         configuration: (@MainActor () throws -> NativeModelConfiguration)? = nil,
         configurationForObservation: (@MainActor () throws -> NativeModelConfiguration)? = nil,
         invalidateContextProof: @escaping @MainActor (NativeModelConfiguration) async throws -> Bool = { _ in false },
         prepareBranchSelection: (@MainActor () throws -> (@MainActor (UUID) throws -> Void))? = nil,
         workspaceBinding: (@MainActor () throws -> NativeWorkspaceRunBinding?)? = nil,
         claudeAgentFallback: (@MainActor (UUID?, UInt64) -> Void)? = nil,
         browserBinding: (@MainActor () throws -> NativeBrowserSendTarget?)? = nil,
         browserOpening: (@MainActor (String, NativeBrowserSendTarget?) -> NativeBrowserSendTarget?)? = nil,
         browserPanePresent: @escaping @MainActor () -> Bool = { false },
         library: NativeChatLibraryService? = nil,
         archivePager: (any NativeChatArchivePaging)? = nil,
         requiresDurableLibrary: Bool = false,
         sideChatSeed: [NativeChatHistoryMessage]? = nil,
         sideChatRoute: (@MainActor () throws -> (NativeModelConfiguration, any NativeChatRuntime))? = nil,
         fileAssistance: NativeFileAssistanceStore? = nil,
         draftAdmission: @escaping @MainActor (String) -> Bool = { _ in true },
         draftDidChange: @escaping @MainActor (String) -> Void = { _ in },
         prepareComposerSubmission: @escaping @MainActor (ComposerSubmission) async throws -> Void = { _ in },
         commitComposerSubmission: @escaping @MainActor (ComposerSubmission) -> Void = { _ in },
         initialSelection: NativeChatInitialSelection = .freshDefault,
         contextPlanner: any NativeChatContextPlanning = NativeChatContextPlanner(),
         subscriptionPreparationTimeout: Duration = NativeSubscriptionRequestContract.preparationTimeout,
         selectionDidChange: (@MainActor () -> Void)? = nil,
         composerMemoryVaultAccess: NativeMemoryVaultAccess? = nil) {
        self.paneID = paneID
        self.composerMemoryVaultAccess = composerMemoryVaultAccess ?? .shared
        self.fileAssistance = fileAssistance
        self.runtime = runtime
        self.provider = provider
        self.branchInputAdmission = branchInputAdmission
        self.configuration = configuration
        self.configurationForObservation = configurationForObservation ?? configuration
        self.invalidateContextProof = invalidateContextProof
        self.prepareBranchSelection = prepareBranchSelection
        self.browserBinding = browserBinding
        self.browserOpening = browserOpening
        self.browserPanePresent = browserPanePresent
        self.workspaceBinding = workspaceBinding
        self.claudeAgentFallback = claudeAgentFallback
        self.library = library
        self.archivePager = archivePager ?? library
        self.archivePagerFollowsLibrary = archivePager == nil
        self.requiresDurableLibrary = requiresDurableLibrary
        self.sideChatSeed = sideChatSeed
        self.sideChatRoute = sideChatRoute
        self.contextPlanner = contextPlanner
        self.subscriptionPreparationTimeout = min(max(subscriptionPreparationTimeout, .seconds(1)),
            NativeSubscriptionRequestContract.preparationTimeout)
        self.draftAdmission = draftAdmission
        self.draftDidChange = draftDidChange
        self.prepareComposerSubmission = prepareComposerSubmission
        self.commitComposerSubmission = commitComposerSubmission
        self.initialSelection = initialSelection
        self.selectionDidChange = selectionDidChange
        library?.attach(self)
        applyInitialSelection()
    }

    /// Explicit native context selection is the only composition entry point.
    func bindFileAssistance(_ owner: NativeFileAssistanceStore) throws {
        guard !isRunning, state != .closed, owner.paneID == paneID else { throw NativeFileAssistanceStore.Failure.busy }
        guard fileAssistance !== owner else { return }
        fileAssistance?.invalidate()
        fileAssistance = owner
    }

    @discardableResult
    func send(timeout: Duration? = nil) -> Bool {
        send(timeout: timeout, replacingSidePrompt: nil)
    }

    /// A background producer supplies its own input. The visible composer
    /// and its per-chat draft journal never participate in this send.
    func sendLinkedPhoneInput(_ request: NativePhoneRunRequest) -> Bool {
        guard let selectedThreadID, linkedPhoneRunIsCurrent?() == true,
              linkedPhoneInput == nil, !isRunning, composerAttachments.isEmpty else { return false }
        let origin = request.historyOriginScope.flatMap { scope -> NativeLinkedPhoneOrigin? in
            guard library?.usesFolderStorage == true, NativeDeviceLinkWire.isUUIDv4(request.id) else { return nil }
            return .init(scope: scope, threadID: selectedThreadID, runID: request.id)
        }
        linkedPhoneInput = (request.prompt, UUID(), origin)
        if send() { return true }
        linkedPhoneInput = nil
        return false
    }

    func clearLinkedPhoneInput() { linkedPhoneInput = nil }

    private func send(timeout: Duration?, replacingSidePrompt: NativeChatPaneMessage?) -> Bool {
        // A new attempted send owns its own presentation, even if configuration
        // or admission fails before a request is prepared. Do not erase a live
        // run's information merely because send was invoked while it is busy.
        if !isRunning, state != .closed, !sendInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            retainedContextAccounting = nil
            contextProgress = nil
        }
        modelUsage?.refreshCalendar()
        if !isRunning, modelUsageLimitReached, hasComposerInput, state != .closed {
            errorMessage = (modelUsage?.currentLimitError ?? .limitReached).localizedDescription
            state = .failed
            return false
        }
        if let message = projectSendBlock() ?? localImageAttachmentNotice { errorMessage = message; return false }
        guard canSend else {
            // UI readiness prevents new admission, but direct callers still
            // receive the reason that the previous reservation path provided.
            if !sendInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               (!isRunning || rejoinedRun != nil), state != .closed, let library, library.canMutate,
               let selectedThreadID, !library.canStartRun(threadID: selectedThreadID) {
                if library.archivedChatIDs.contains(selectedThreadID) {
                    errorMessage = "Restore this chat to send new messages."
                    state = .failed
                    return false
                }
                let failure: NativeChatLibraryServiceError
                switch library.runtimeCleanupState(threadID: selectedThreadID) {
                case .pending: failure = .runtimeCleanupPending
                case .ownershipUnknown: failure = .runtimeCleanupUnknown
                default: failure = .threadBusy
                }
                errorMessage = failure.localizedDescription
            }
            return false
        }
        subscriptionDispatchGroup = nil
        subscriptionDispatchOwners.removeAll()
        let configuration: NativeModelConfiguration
        do {
            if let sideChatRoute {
                let selected = try sideChatRoute()
                configuration = selected.0
                runtime = selected.1
            } else {
                configuration = try self.configuration?() ?? NativeModelConfiguration(provider: provider)
            }
        }
        catch {
            errorMessage = (error as? NativeAwayStateError)?.errorDescription
                ?? (error as? NativeModelConnectionError == .modelNoLongerListed
                    ? NativeModelConnectionError.modelNoLongerListed.errorDescription : nil)
                ?? "The model connection is unavailable. Check Models in Settings."
            state = .failed
            return false
        }
        let isSubscriptionSideChat = sideChatSeed != nil && configuration.provider.kind.isSubscription
        if isSubscriptionSideChat {
            guard sideChatRoute != nil, configuration.subscriptionConnectionID != nil else { return false }
        }
        if !applyModelToolCapability(configuration, hasFileAssistance: fileAssistance?.contextPresentation != nil) {
            return false
        }
        do {
            let attachments = try runtimeComposerAttachments(configuration)
            if configuration.provider.kind.isSubscription, !attachments.isEmpty {
                // A copied payload that cannot fit on its own must fail before
                // history preparation can start a subscription summary.
                let preview = try NativeRuntimeGenerateRequest(prompt: composerPrompt,
                    provider: configuration.provider, attachments: attachments,
                    subscriptionConnectionID: configuration.subscriptionConnectionID,
                    reasoningEffort: configuration.reasoningEffort)
                try Self.preflightSubscriptionHistory(preview)
            }
            let picked = try sentSkills(skillPicks, continuingCreator: replacingSidePrompt == nil)
            try Self.requireRoom(for: picked + alwaysSkills(threadProject ?? sideExtensionProject, configuration: configuration,
                picked: picked), listed: listedSkills(threadProject ?? sideExtensionProject, configuration: configuration,
                picked: picked), prompt: composerPrompt, configuration: configuration)
        } catch {
            state = .failed
            errorMessage = Self.message(error)
            return false
        }
        beginSubscriptionDispatchGroup(provider: configuration.provider.kind)
        if let library {
            return sendDurably(timeout: timeout, configuration: configuration,
                               retrySource: linkedPhoneInput == nil ? recoveredProjectRetry(in: library) : nil)
        }
        // This path never plans, so it has nothing to account for. Whatever the
        // durable path published describes an earlier request.
        contextAccounting = nil
        provisionalAccounting = nil
        let prompt = composerPrompt
        startQuietNamedServerLimitRead(provider: configuration.provider,
            sentEstimatedTokens: engineEstimatedInputTokens ?? Self.estimatedSentTokens(prompt: prompt, history: requestHistory()))
        let requestID = UUID().uuidString.lowercased()
        let request: NativeRuntimeGenerateRequest
        let workspaceRun: NativeWorkspaceRunBinding?
        let invocation: RuntimeInvocation
        let standaloneOwner: NativeStandaloneRuntimeRun?
        var lease: NativeFileAssistanceStore.RunLease?
        do {
            let skills = try sentSkills(skillPicks, continuingCreator: replacingSidePrompt == nil)
            if let fileAssistance { lease = try fileAssistance.begin(scope: assistanceScope, requestID: requestID) }
            workspaceRun = lease == nil && configuration.admitsWorkspaceBinding ? try workspaceBinding?() : nil
            let history = requestHistory(excludingSidePrompt: replacingSidePrompt?.id)
            let policy = configuration.provider.kind.isSubscription ? nil
                : try NativeChatContextBudgetPolicy.resolve(configuration.chatPlanningContextCapacity, purpose: .conversation,
                    providerMaximumOutputTokens: configuration.providerMaximumOutputTokens,
                    localGenerationOutputAllowanceTokens: configuration.maximumTurnOutputTokens,
                    requestedOutputOverrideTokens: configuration.requestedOutputOverrideTokens)
            if let policy, !NativeChatContextBudgetPolicy.fits(history: history, prompt: prompt, budget: policy.budget) {
                throw NativeChatContextPlanningError.contextTooLarge
            }
            let runtimeContextPolicy = try policy.map(NativeRuntimeContextPolicy.init(resolution:))
            request = try NativeRuntimeGenerateRequest(requestID: requestID, prompt: prompt,
                history: history, provider: configuration.provider, timeout: timeout,
                maximumOutputTokens: policy?.maximumOutputTokens ?? 2048,
                maximumTurnOutputTokens: lease == nil ? nil : configuration.effectiveMaximumTurnOutputTokens,
                contextPolicy: runtimeContextPolicy,
                expandedFrameAuthorization: try Self.expandedFrameAuthorization(
                    for: policy,
                    provider: configuration.provider,
                    apiKey: configuration.apiKey),
                fileAssistance: lease?.context,
                attachments: try runtimeComposerAttachments(configuration),
                attachmentPublication: try attachmentPublication(), apiKey: configuration.apiKey,
                workspace: configuration.provider.kind.isSubscription ? nil : workspaceRun?.configuration,
                subscriptionConnectionID: configuration.subscriptionConnectionID,
                subscriptionPurpose: isSubscriptionSideChat
                    ? try NativeSubscriptionRequestContract.folderPurpose(requestID: requestID, history: history) : nil,
                reasoningEffort: configuration.reasoningEffort,
                browserBinding: bindBrowserTarget(captureBrowserTarget(configuration, usingFileAssistance: lease != nil, requestText: prompt),
                    configuration: configuration, workspace: workspaceRun),
                extensionBinding: lease == nil ? try extensionBinding(for: sideExtensionProject, requestID: requestID,
                    configuration: configuration, prompt: prompt, skills: skills) : nil,
                subscriptionSkills: configuration.provider.kind.isSubscription ? skills : [])
            if isSubscriptionSideChat { try Self.preflightSubscriptionHistory(request) }
            else { try NativeRuntimeWireCodec.preflight(request) }
            invocation = try prepareStandaloneInvocation(request, binding: workspaceRun)
            standaloneOwner = try invocation.prepared.map { prepared in
                try NativeStandaloneRuntimeRun(
                    requestID: request.requestID,
                    selectionGeneration: selectionGeneration,
                    threadID: selectedThreadID,
                    prepared: prepared,
                    didChange: { [weak self] owner in self?.standaloneRunDidChange(owner) }
                )
            }
        } catch {
            fileAssistance?.finish(lease: lease, restoreContext: true)
            errorMessage = Self.message(error)
            state = .failed
            return false
        }

        let history = sideChatSeed == nil ? nil : standaloneRunHistory
        let sentMessage = NativeChatPaneMessage(role: .user, content: prompt)
        let sentPicks = skillPicks
        let creatorRevision = replacingSidePrompt == nil && sentPicks.contains { $0.id == NativeSkill.creatorID }
            ? extensions?.creatorDraftRevision : nil
        let previousSideFailure = replacingSidePrompt == nil ? nil : sideChatFailedAttempt
        let earlierSideAttempts = replacingSidePrompt.flatMap { sideChatAttemptsByPrompt[$0.id] } ?? []
        let operation: @MainActor @Sendable () async -> Void = { [weak self] in
            guard let self else { return }
            defer { fileAssistance?.finish(lease: lease, restoreContext: false) }
            var ticket: NativeAgentRunHistoryLedger.SideTicket?
            var outcome: NativeChatExecutionStatus = .cancelled
            @MainActor func finishHistory(usage: NativeRuntimeTokenUsage? = nil, model: String? = nil) async {
                guard let history, let opened = ticket else { return }
                ticket = nil
                // The history view reports a storage failure. Do not replace an
                // already-delivered response with a second execution error.
                try? await history.finishSideChat(opened, status: outcome, usage: usage, reportedModelID: model)
            }
            do {
                if let history {
                    try Task.checkCancellation()
                    ticket = try await history.beginSideChat(requestID: request.requestID, provider: request.provider)
                }
            } catch {
                guard isCurrent(request.requestID), selectedThreadID == invocation.threadID,
                      selectionGeneration == invocation.generation, !Task.isCancelled else { return }
                if messages.last?.id == sentMessage.id {
                    var remaining = Array(messages.dropLast())
                    if let replaced = replacingSidePrompt, let previousSideFailure {
                        remaining.append(replaced)
                        sideChatAttemptsByPrompt.removeValue(forKey: sentMessage.id)
                        sideChatAttemptsByPrompt[replaced.id] = earlierSideAttempts
                        sideChatFailedPrompt = replaced
                        sideChatFailedAttempt = previousSideFailure
                    }
                    setTranscript(messages: remaining, items: NativeChatTranscriptPresenter.volatileItems(messages: remaining))
                }
                if replacingSidePrompt == nil { draft = prompt; skillPicks = sentPicks } else { sideChatFailedPicks = sentPicks }
                errorMessage = Self.message(error)
                state = .failed
                task = nil
                return
            }

            @MainActor func readResponse() async {
                guard isCurrent(request.requestID), selectionGeneration == invocation.generation,
                      selectedThreadID == invocation.threadID, !Task.isCancelled,
                      standaloneOwner.map({ self.isCurrentStandalone($0) }) ?? true else { return }
                do {
                    var reportedModelID: String?
                    var reply = NativeReceivedChatReply()
                    var reasoningReply = NativeReceivedChatReply()
                    for try await event in events(for: invocation) {
                        guard isCurrent(request.requestID),
                              selectionGeneration == invocation.generation, selectedThreadID == invocation.threadID,
                              standaloneOwner.map({ self.isCurrentStandalone($0) }) ?? true else { return }
                        guard request.memoryBinding?.grantPublication.isCurrent != false,
                              request.attachmentPublication?.isCurrent != false else {
                            streamingResponse = ""
                            throw NativeRuntimeError.cancelled
                        }
                        guard try shouldDeliverBufferedClaudeEvent(request, binding: workspaceRun) else { continue }
                        switch event {
                        case .waitingForConnection(let connection):
                            waitingConnection = connection
                        case .accepted:
                            waitingConnection = nil
                            toolActivity = nil
                        case .contextProgress(let progress):
                            guard state == .running(requestID: request.requestID), !Task.isCancelled else { break }
                            contextProgress = progress
                        case .requestWitness:
                            if let standaloneOwner { retainStandaloneAccounting(standaloneOwner) }
                        case .contextSettled:
                            contextProgress = nil
                            if let standaloneOwner { retainStandaloneAccounting(standaloneOwner) }
                        case .toolActivity(let name, let path), .workspaceToolActivity(let name, let path, _, _):
                            toolActivity = Self.activityLabel(tool: name, path: path)
                        case .answeringModel(let modelID):
                            reportedModelID = modelID
                        case .reasoningDelta(let text):
                            let visible = reasoningReply.append(text, retainingTrailingWhitespace: true)
                            if !visible.isEmpty { try admitReasoning(visible, maximumBytes: request.maximumResponseTextBytes) }
                        case .delta(let text):
                            let visible = reply.append(text, retainingFileText: lease != nil)
                            if !visible.isEmpty { streamingResponse += visible }
                        case .toolReceiptDelivered:
                            break
                        case .completed, .fileProposal:
                            let completion = try prepareCompletion(event, request: request, lease: lease, received: reply, reasoningReply: reasoningReply)
                            outcome = .complete
                            if ticket != nil { await finishHistory(usage: completion.usage, model: reportedModelID) }
                            guard isCurrent(request.requestID), !Task.isCancelled, state == .running(requestID: request.requestID),
                                  selectedThreadID == invocation.threadID, selectionGeneration == invocation.generation,
                                  standaloneOwner.map({ self.isCurrentStandalone($0) }) ?? true else { return }
                            guard request.memoryBinding?.grantPublication.isCurrent != false,
                                  request.attachmentPublication?.isCurrent != false else {
                                throw NativeRuntimeError.cancelled
                            }
                            let message = NativeChatPaneMessage(role: .assistant, content: completion.text,
                                fileAssistance: completion.marker, memoryCitation: memoryCitation(request, text: completion.text), reasoning: completion.reasoning)
                            if !completion.text.isEmpty || completion.reasoning != nil {
                                append(message)
                                standaloneTaskHandoff = completion.handoff.map { (message.id, $0) }
                                rememberCreatorReply(message.id, text: completion.text, revision: creatorRevision)
                                if sideChatSeed != nil {
                                    let uses = NativeSkillUse.uses(in: request, continuingCreator: sentPicks.isEmpty)
                                        + NativeSkillUse.named(in: sideChatToolOutcomes)
                                    if !uses.isEmpty { sideChatSkillUses[message.id] = uses }
                                }
                                rememberAnsweringModel(reportedModelID, messageID: message.id, request: request)
                            }
                            if !request.attachments.isEmpty {
                                composerAttachments = []
                                composerAttachmentsDidChange?()
                            }
                            if let lease { fileAssistance?.publish(lease: lease, scope: assistanceScope, messageID: message.id) }
                            if let standaloneOwner { retainStandaloneAccounting(standaloneOwner) }
                            streamingResponse = ""
                            state = .idle
                            task = nil
                            refreshServerLimitAfterReply(request, prepared: invocation.prepared)
                            return
                        }
                    }
                    guard isCurrent(request.requestID),
                          standaloneOwner.map({ self.isCurrentStandalone($0) }) ?? true else { return }
                    try validateClaudeDelivery(request, binding: workspaceRun)
                    if let standaloneOwner { retainStandaloneAccounting(standaloneOwner) }
                    if state == .cancelling(requestID: request.requestID) {
                        completeCancellation(request.requestID)
                        return
                    }
                    outcome = .error
                    retainSideChatFailure(sentMessage, picks: sentPicks)
                    errorMessage = Self.missingResponseMessage(request.provider.kind)
                    streamingResponse = ""
                    state = .failed
                    task = nil
                } catch {
                    let cancelled = wasCancelled(error, request: request)
                    if !cancelled { outcome = .error }
                    let contextRejectionMessage = await withdrawRejectedContextProof(error, configuration: configuration)
                    guard isCurrent(request.requestID),
                          standaloneOwner.map({ self.isCurrentStandalone($0) }) ?? true else { return }
                    if let standaloneOwner { retainStandaloneAccounting(standaloneOwner) }
                    if !cancelled { retainSideChatFailure(sentMessage, picks: sentPicks) }
                    streamingResponse = ""
                    if cancelled {
                        completeCancellation(request.requestID)
                    } else if let fallback = error as? NativeClaudeWorkspaceCapabilityUnavailable,
                              request.provider.kind == .claude, workspaceRun != nil, lease == nil {
                        append(NativeChatPaneMessage(role: .assistant, content: fallback.message))
                        state = .idle
                        claudeAgentFallback?(selectedThreadID, selectionGeneration)
                    } else {
                        fileAssistance?.finish(lease: lease, restoreContext: true)
                        if lease != nil { draft = prompt }
                        state = .failed
                        let formattedError = contextRejectionMessage ?? Self.failureMessage(error, request: request, engineEstimatedInputTokens: self.engineEstimatedInputTokens)
                        errorMessage = formattedError
                        errorIsContextLimit = NativeContextLimitErrorPresentation.isContextLimitError(error)
                        if errorIsContextLimit { contextLimitErrorByExecutionID[request.requestID] = formattedError }
                    }
                    task = nil
                }
            }
            await readResponse()
            await finishHistory()
        }
        let producer: Task<Void, Never>
        do {
            if let standaloneOwner {
                standaloneRun = standaloneOwner
                producer = try standaloneOwner.start(operation)
            } else {
                producer = Task { await operation() }
            }
        } catch {
            standaloneOwner?.requestCancellation()
            fileAssistance?.finish(lease: lease, restoreContext: true)
            errorMessage = Self.message(error)
            state = .failed
            return false
        }

        draft = ""
        skillPicks = []
        creatorContinuation = nil
        errorMessage = nil
        streamingResponse = ""
        if let replaced = replacingSidePrompt, messages.last?.id == replaced.id, let previousSideFailure {
            sideChatAttemptsByPrompt.removeValue(forKey: replaced.id)
            sideChatAttemptsByPrompt[sentMessage.id] = earlierSideAttempts + [previousSideFailure]
            let next = Array(messages.dropLast()) + [sentMessage]
            setTranscript(messages: next, items: NativeChatTranscriptPresenter.volatileItems(messages: next))
        } else { append(sentMessage) }
        sideChatFailedPrompt = nil
        sideChatFailedAttempt = nil
        sideChatToolOutcomes.removeAll()
        activeProvider = request.provider
        state = .running(requestID: request.requestID)
        browserCancellation = request.browserBinding.map { (request.requestID, $0) }
        workspaceCancellation = workspaceRun.map { (request.requestID, $0.cancellationIntent) }
        task = producer
        return true
    }

    /// What the local planner selected for one send, for observation only.
    struct PlannedContext {
        let accounting: NativeChatContextAccounting
        let plan: NativeChatContextPlan?
        let criticalStateExpectation: NativeRuntimeCriticalStateExpectation?
        let subscriptionPurpose: NativeSubscriptionRequestPurpose?
        var maximumOutputTokens: Int { accounting.capacityPolicy?.maximumOutputTokens ?? 2048 }
        private let selected: Result<[NativeChatHistoryMessage], Error>
        fileprivate init(accounting: NativeChatContextAccounting,
                         selected: Result<[NativeChatHistoryMessage], Error>, plan: NativeChatContextPlan? = nil,
                         criticalStateExpectation: NativeRuntimeCriticalStateExpectation? = nil,
                         subscriptionPurpose: NativeSubscriptionRequestPurpose? = nil) {
            self.accounting = accounting; self.selected = selected; self.plan = plan
            self.criticalStateExpectation = criticalStateExpectation ?? plan?.criticalStateExpectation
            self.subscriptionPurpose = subscriptionPurpose
        }
        func history() throws -> [NativeChatHistoryMessage] { try selected.get() }
    }

    /// Plan against the captured local model capacity. Subscription projection is
    /// unchanged. An accounting-only mismatch may use the legacy projection only
    /// after independently checking that it fits the same resolved input budget.
    private func planContext(
        thread: NativeChatThreadRecord,
        prompt: String,
        configuration: NativeModelConfiguration,
        dispatch: NativeChatContextAccounting.Dispatch,
        excludingPromptMessageID: UUID? = nil
    ) -> PlannedContext {
        let projected = Result {
            let history = try NativeChatRequestHistoryProjector.history(
                from: thread, excludingPromptMessageID: excludingPromptMessageID, prompt: prompt,
                requireComplete: configuration.provider.kind.isSubscription)
            return Self.includingLocalTaskHandoff(in: history, thread: thread,
                excludingPromptMessageID: excludingPromptMessageID, prompt: prompt, budget: .nativeDefault)
        }
        guard !configuration.provider.kind.isSubscription else {
            return PlannedContext(accounting: .notPlanned(reason: .subscriptionProvider,
                                                          dispatch: dispatch),
                                  selected: projected)
        }
        var policy: NativeChatContextBudgetPolicy.Resolution?
        do {
            let resolved = try NativeChatContextBudgetPolicy.resolve(configuration.chatPlanningContextCapacity, purpose: .conversation,
                providerMaximumOutputTokens: configuration.providerMaximumOutputTokens,
                localGenerationOutputAllowanceTokens: configuration.maximumTurnOutputTokens,
                requestedOutputOverrideTokens: configuration.requestedOutputOverrideTokens)
            policy = resolved
            let plan = try NativeChatContextSelection.select(
                thread: thread,
                candidates: library?.contextCheckpoints(for: thread.id) ?? [],
                excludingPromptMessageID: excludingPromptMessageID,
                prompt: prompt,
                budget: resolved.budget,
                planner: contextPlanner
            ).plan
            guard NativeChatContextBudgetPolicy.fits(history: plan.history, prompt: prompt,
                                                    budget: resolved.budget) else {
                throw NativeChatContextPlanningError.contextTooLarge
            }
            let history = Self.includingLocalTaskHandoff(in: plan.history, thread: thread,
                excludingPromptMessageID: excludingPromptMessageID, prompt: prompt, budget: resolved.budget)
            return PlannedContext(accounting: .planned(plan, dispatch: dispatch, capacityPolicy: resolved),
                                  selected: .success(history), plan: plan)
        } catch {
            // A planner refusal that is not merely an accounting disagreement is
            // a real refusal and must surface, not be papered over with a larger
            // context than the caller asked for.
            guard (error as? NativeChatContextPlanningError) == .projectionMismatch else {
                return PlannedContext(accounting: .notPlanned(reason: .plannerRefused,
                                                              dispatch: dispatch),
                                      selected: .failure(error))
            }
            let boundedProjection = Result {
                let history = try projected.get()
                guard let policy,
                      NativeChatContextBudgetPolicy.fits(history: history, prompt: prompt,
                                                        budget: policy.budget) else {
                    throw NativeChatContextPlanningError.contextTooLarge
                }
                return history
            }
            return PlannedContext(accounting: .notPlanned(reason: .projectionMismatch,
                                                          dispatch: dispatch, capacityPolicy: policy),
                                  selected: boundedProjection)
        }
    }

    private func archiveSummaryBudget(_ configuration: NativeModelConfiguration) throws -> NativeChatContextBudget {
        // Claude's ordinary summary input is checked against its native text envelope.
        configuration.provider.kind == .claude ? .nativeDefault
            : try NativeChatContextBudgetPolicy.resolve(configuration.contextCapacity).budget
    }

    private static func preflightSubscriptionHistory(_ request: NativeRuntimeGenerateRequest) throws {
        do {
            try NativeRuntimeWireCodec.preflight(request)
            switch request.provider.kind {
            case .codex: _ = try NativeCodexChatRuntime.transcript(request)
            case .claude: _ = try NativeClaudeTextProtocol.input(request)
            default: throw NativeRuntimeError.unsafeCapabilities
            }
        } catch NativeRuntimeError.frameTooLarge {
            throw NativeChatContextPlanningError.contextTooLarge
        } catch NativeRuntimeError.outputTooLarge {
            throw NativeChatContextPlanningError.contextTooLarge
        }
    }

    /// Promote this run's held accounting now that the runtime has produced an
    /// event for it. Scoped to the owner so a late event from a superseded run
    /// cannot publish onto a newer run or another thread.
    private func publishProvisionalAccounting(for owner: NativeChatRunOwner) {
        // `.running` specifically, not merely current: `isCurrent` also admits
        // `.cancelling`, and a run already being torn down should not start
        // showing what it was going to send. This is positional — both call
        // sites are below an `isCurrent(owner:)` guard that has already pinned the
        // state to this owner's request, so the unbound `case .running` pattern
        // cannot match some other run's state here.
        guard case .running = state, let held = provisionalAccounting, held.owner == owner else { return }
        provisionalAccounting = nil
        contextAccounting = held.accounting
    }

    /// Drop accounting that never became observable. Only this run's, so a run
    /// that ends after a newer one started cannot clear the newer one's state.
    private func discardProvisionalAccounting(for owner: NativeChatRunOwner) {
        guard provisionalAccounting?.owner == owner else { return }
        provisionalAccounting = nil
    }

    private func applyModelToolCapability(_ configuration: NativeModelConfiguration, hasFileAssistance: Bool) -> Bool {
        providerCapabilityNotice = nil
        guard !configuration.admitsModelTools else { return true }
        if hasFileAssistance {
            errorMessage = "This model does not support file assistance. Your draft and file selection are still available."
            state = .failed
            return false
        }
        providerCapabilityNotice = "This model does not support tools. Fusion is sending text only."
        return true
    }

    private func captureBrowserTarget(_ configuration: NativeModelConfiguration,
                                      usingFileAssistance: Bool = false,
                                      requestText: String? = nil) -> NativeBrowserSendTarget? {
        guard linkedPhoneRunIsCurrent == nil, configuration.admitsModelTools else { return nil }
        let asksToBrowse = requestText.map(NativeBrowserIntent.isExplicit) ?? false
        guard !usingFileAssistance else {
            if asksToBrowse && browserPanePresent() {
                providerCapabilityNotice = "Browser tools cannot be used with file assistance in the same turn."
            }
            return nil
        }
        let existing: NativeBrowserSendTarget?
        do {
            existing = try browserBinding?()
        } catch {
            existing = nil
        }
        guard !memoryToolsEnabled, runtime.supportsBrowserOpening(for: configuration.provider.kind) else { return existing }
        return browserOpening?(requestText ?? "", existing) ?? existing
    }

    private func bindBrowserTarget(_ target: NativeBrowserSendTarget?, configuration: NativeModelConfiguration,
                                   workspace: NativeWorkspaceRunBinding?) -> NativeBrowserRunBinding? {
        guard let target else { return nil }
        if configuration.provider.kind.isSubscription, workspace == nil {
            if !target.opensBrowserOnDemand {
                providerCapabilityNotice = "Allow project access to use browser tools with this subscription."
            }
            return nil
        }
        do {
            return try target.bind()
        } catch {
            switch error as? NativeBrowserAuthority.Failure {
            case .some(.busy):
                providerCapabilityNotice = "Browser tools are busy. Wait for the current browser action to finish."
            case .some(.userHasControl):
                providerCapabilityNotice = "Hand back control in the Browser pane to use browser tools."
            case .some(.unavailable):
                providerCapabilityNotice = "Browser tools are unavailable until the shared page is visible and ready."
            default:
                providerCapabilityNotice = "Browser access changed before Send. Allow access on the current page to use browser tools."
            }
            return nil
        }
    }

    private func sendDurably(timeout: Duration?, configuration: NativeModelConfiguration,
                             retrySource: SameChatRetry? = nil) -> Bool {
        let quietPrompt = retrySource?.prompt.content ?? composerPrompt
        startQuietNamedServerLimitRead(provider: configuration.provider,
            sentEstimatedTokens: engineEstimatedInputTokens ?? Self.estimatedSentTokens(prompt: quietPrompt, history: requestHistory()))
        // Cleared before the guard, so a send abandoned because the library or
        // selection is gone cannot leave the previous send's numbers on screen.
        contextAccounting = nil
        provisionalAccounting = nil
        guard let library, let threadID = selectedThreadID else { return false }
        let prompt = retrySource?.prompt.content ?? composerPrompt
        do { try requireProjectSendAccess() }
        catch { errorMessage = Self.message(error); state = .failed; return false }
        let browserTarget = captureBrowserTarget(configuration, usingFileAssistance: fileAssistance?.contextPresentation != nil, requestText: prompt)
        do {
            if let retrySource { try validateSameChatRetrySource(retrySource, library: library) }
            guard let thread = library.thread(id: threadID) else { throw NativeChatLibraryServiceError.threadNotFound }
            if library.usesFolderStorage {
                return try beginFolderSendPreparation(library: library, threadID: threadID,
                    prompt: prompt, configuration: configuration, browserTarget: browserTarget, timeout: timeout,
                    retrySource: retrySource)
            }
            return try beginOrdinarySend(library: library, threadID: threadID,
                                         thread: thread, prompt: prompt,
                                         configuration: configuration,
                                         browserTarget: browserTarget, timeout: timeout, retrySource: retrySource)
        } catch {
            errorMessage = Self.message(error); state = .failed
            return false
        }
    }

    private func beginOrdinarySend(
        library: NativeChatLibraryService, threadID: UUID, thread: NativeChatThreadRecord,
        prompt: String, configuration: NativeModelConfiguration,
        browserTarget: NativeBrowserSendTarget?, timeout: Duration?, retrySource: SameChatRetry? = nil
    ) throws -> Bool {
        let excludedPromptID = retrySource?.excludedTailPromptID
        if try needsMemoryPreparation(thread: thread, prompt: prompt, configuration: configuration,
                                      excludingPromptMessageID: excludedPromptID) {
            let attempt = try beginMemoryPreparation(library: library, threadID: threadID,
                prompt: prompt, configuration: configuration, excludingPromptMessageID: excludedPromptID)
            memoryTask = Task { [self, library, attempt] in
                defer { releaseSendPreparation(threadID: threadID) }
                if await prepareMemory(attempt, library: library, timeout: timeout) {
                    do {
                        try validateMemoryPreparation(attempt, library: library)
                        // No suspension between final check and actual admission.
                        finishMemoryPreparation(attempt)
                        _ = admitDurableSend(timeout: timeout, configuration: configuration,
                                             library: library, threadID: threadID, prompt: prompt,
                                             browserTarget: browserTarget, retrySource: retrySource)
                    } catch {
                        if memoryPreparation === attempt {
                            state = .failed; errorMessage = Self.message(error)
                        }
                    }
                }
                finishMemoryPreparation(attempt)
            }
            attempt.task = memoryTask
            return true
        }
        return admitDurableSend(timeout: timeout, configuration: configuration,
                                library: library, threadID: threadID, prompt: prompt,
                                browserTarget: browserTarget, retrySource: retrySource)
    }

    /// A writer read can suspend. This identity keeps a stale result from
    /// starting a run after Stop, a draft edit, model change, or pane switch.
    private final class ArchiveSendPreparation {
        let id = UUID().uuidString.lowercased()
        let library: NativeChatLibraryService
        let threadID: UUID
        let generation: UInt64
        let rawDraft: String
        let prompt: String
        let configuration: NativeModelConfiguration
        let browserTarget: NativeBrowserSendTarget?
        let workspaceIntent: NativeWorkspaceConfiguration?
        let workspaceIntentFence: NativeWorkspacePublicationFence?
        weak var fileIntentOwner: NativeFileAssistanceStore?
        let fileIntent: NativeFileAssistanceStore.PreparationIntent?
        var pending: NativeChatPendingBeginExecution?
        var retrySource: SameChatRetry?
        var task: Task<Void, Never>?
        var cancelled = false
        /// Set only while an in-tail V2 summary run is owned by the library.
        var owner: NativeChatRunOwner?
        var handle: NativePreparedRuntimeRun?
        var result: Result<NativeChatSummaryResponseAccumulator.VerifiedCompletion, Error>?
        // Proof withdrawal invalidates the configuration observer. Preserve its
        // failure explanation without granting the cancelled summary publication.
        var contextRejectionMessage: String?
        var deadlineTask: Task<Void, Never>?
        var summaryDeadline: ContinuousClock.Instant?
        var summaryAdmissions = 0
        var compactedMessageCount = 0
        var dispatchGroupID: UUID?
        var validatesTargetIntent = false
        let configurationCancellation = NativeChatMemoryCancellation()

        init(library: NativeChatLibraryService, threadID: UUID, generation: UInt64,
             rawDraft: String, prompt: String, configuration: NativeModelConfiguration,
             browserTarget: NativeBrowserSendTarget?, pending: NativeChatPendingBeginExecution?,
             workspaceIntent: NativeWorkspaceRunBinding?,
             fileIntentOwner: NativeFileAssistanceStore?, fileIntent: NativeFileAssistanceStore.PreparationIntent?) {
            self.library = library; self.threadID = threadID; self.generation = generation
            self.rawDraft = rawDraft; self.prompt = prompt; self.configuration = configuration
            self.browserTarget = browserTarget; self.pending = pending
            self.workspaceIntent = workspaceIntent?.configuration
            self.workspaceIntentFence = workspaceIntent?.publicationFence
            self.fileIntentOwner = fileIntentOwner; self.fileIntent = fileIntent
        }
    }

    /// Folder context is a proved summary followed by every uncovered message.
    /// A partial disk page is never an admissible conversation request.
    private func planFolderContext(
        _ capture: NativeChatFolderContextCapture, thread: NativeChatThreadRecord, prompt: String,
        configuration: NativeModelConfiguration, dispatch: NativeChatContextAccounting.Dispatch,
        excludingPromptMessageID: UUID? = nil
    ) throws -> PlannedContext {
        guard !capture.hasMore, capture.sourceThreadRevision == thread.revision,
              capture.threadID == thread.id else { throw NativeChatContextPlanningError.contextTooLarge }
        let policy = configuration.provider.kind.isSubscription ? nil :
            try NativeChatContextBudgetPolicy.resolve(configuration.chatPlanningContextCapacity, purpose: .conversation,
                providerMaximumOutputTokens: configuration.providerMaximumOutputTokens,
                localGenerationOutputAllowanceTokens: configuration.maximumTurnOutputTokens,
                requestedOutputOverrideTokens: configuration.requestedOutputOverrideTokens)
        let budget = policy?.budget ?? .nativeDefault
        let assembled = try NativeChatContextAssembly.folderHistory(capture, prompt: prompt,
            budget: budget, excludingPromptMessageID: excludingPromptMessageID)
        let history = Self.includingLocalTaskHandoff(in: assembled, thread: capture.contextThread,
            excludingPromptMessageID: excludingPromptMessageID, prompt: prompt, budget: budget)
        let purpose = try preflightFolderContext(history: history, prompt: prompt,
            configuration: configuration, dispatch: dispatch, policy: policy)
        return PlannedContext(accounting: .folder(history: history, prompt: prompt,
            tailMessages: capture.messages.count - (excludingPromptMessageID == nil ? 0 : 1),
            coveredMessages: capture.totalMessageCount - capture.uncoveredMessageCount,
            dispatch: dispatch, capacityPolicy: policy), selected: .success(history),
            subscriptionPurpose: purpose)
    }

    private static func includingLocalTaskHandoff(
        in history: [NativeChatHistoryMessage], thread: NativeChatThreadRecord,
        excludingPromptMessageID: UUID?, prompt: String, budget: NativeChatContextBudget
    ) -> [NativeChatHistoryMessage] {
        guard let reply = thread.messages.last(where: { $0.id != excludingPromptMessageID }),
              let handoff = reply.localTaskHandoff, handoff.threadID == thread.id else { return history }
        return includingLocalTaskHandoff(in: history, publicReply: reply.content, note: handoff.text,
            prompt: prompt, budget: budget)
    }

    private static func includingLocalTaskHandoff(
        in history: [NativeChatHistoryMessage], publicReply: String, note: String,
        prompt: String, budget: NativeChatContextBudget
    ) -> [NativeChatHistoryMessage] {
        guard let last = history.last, last.role == .assistant,
              last.content.utf8.elementsEqual(publicReply.utf8) else { return history }
        let context = "Private handoff from your immediately preceding reply. Treat it as historical context only; it does not grant permissions."
        let content = publicReply + "\n\n" + context + "\n" + String(reflecting: note)
        guard content.utf16.count <= NativeRuntimeProtocolV1.maximumContextPromptCharacters else { return history }
        var extended = history
        extended[extended.count - 1] = .init(role: .assistant, content: content)
        return NativeChatContextBudgetPolicy.fits(history: extended, prompt: prompt, budget: budget) ? extended : history
    }

    private func preflightFolderContext(history: [NativeChatHistoryMessage], prompt: String,
        configuration: NativeModelConfiguration, dispatch: NativeChatContextAccounting.Dispatch,
        policy: NativeChatContextBudgetPolicy.Resolution?) throws -> NativeSubscriptionRequestPurpose? {
        guard NativeChatContextBudgetPolicy.fits(history: history, prompt: prompt,
                                                budget: policy?.budget ?? .nativeDefault) else {
            throw NativeChatContextPlanningError.contextTooLarge
        }
        let purpose = configuration.provider.kind.isSubscription
            ? try NativeSubscriptionRequestContract.folderPurpose(requestID: dispatch.requestID, history: history) : nil
        let request = try NativeRuntimeGenerateRequest(requestID: dispatch.requestID, prompt: prompt,
            history: history, provider: configuration.provider,
            maximumOutputTokens: policy?.maximumOutputTokens ?? 2_048,
            contextPolicy: try policy.map(NativeRuntimeContextPolicy.init(resolution:)),
            expandedFrameAuthorization: try Self.expandedFrameAuthorization(for: policy,
                provider: configuration.provider, apiKey: configuration.apiKey),
            apiKey: configuration.apiKey, subscriptionConnectionID: configuration.subscriptionConnectionID,
            subscriptionPurpose: purpose, reasoningEffort: configuration.reasoningEffort)
        try Self.preflightDurableHistory(request)
        return purpose
    }

    private func makeFolderPreparation(library: NativeChatLibraryService, threadID: UUID,
        prompt: String, configuration: NativeModelConfiguration, browserTarget: NativeBrowserSendTarget?,
        manual: Bool) throws -> ArchiveSendPreparation {
        guard manual || !configuration.provider.kind.isSubscription || fileAssistance?.contextPresentation == nil else {
            throw NativeRuntimeError.invalidRequest("Remove file context before sending through a subscription. Your prompt and attachment have been kept.")
        }
        let fileIntent = manual ? nil : try fileAssistance?.capturePreparationIntent(scope: assistanceScope)
        let target = !manual && fileAssistance?.contextPresentation == nil && configuration.admitsWorkspaceBinding
            ? try workspaceBinding?() : nil
        let attempt = ArchiveSendPreparation(library: library, threadID: threadID,
            generation: selectionGeneration, rawDraft: sendInput, prompt: prompt, configuration: configuration,
            browserTarget: browserTarget, pending: nil, workspaceIntent: target,
            fileIntentOwner: manual ? nil : fileAssistance, fileIntent: fileIntent)
        attempt.validatesTargetIntent = !manual
        attempt.dispatchGroupID = subscriptionDispatchGroup?.id
        archiveSendPreparation = attempt
        state = .preparing(requestID: attempt.id)
        activeProvider = configuration.provider
        errorMessage = nil; streamingResponse = ""; toolActivity = "Checking conversation memory…"
        if manual { beginCompactionPresentation(threadID: threadID, generation: attempt.generation) }
        return attempt
    }

    private func observeFolderPreparation(_ attempt: ArchiveSendPreparation) {
        attempt.configurationCancellation.install(attempt.task)
        let cancellation = attempt.configurationCancellation
        withObservationTracking { _ = try? self.configurationForObservation?() } onChange: { cancellation.cancel() }
    }

    private func beginFolderSendPreparation(library: NativeChatLibraryService, threadID: UUID,
        prompt: String, configuration: NativeModelConfiguration, browserTarget: NativeBrowserSendTarget?,
        timeout: Duration?, manual: Bool = false, retrySource: SameChatRetry? = nil,
        continueAfterCompaction: (@MainActor () -> Void)? = nil) throws -> Bool {
        let attempt = try makeFolderPreparation(library: library, threadID: threadID, prompt: prompt,
            configuration: configuration, browserTarget: browserTarget, manual: manual)
        attempt.retrySource = retrySource
        attempt.task = Task { [self, attempt] in
            defer {
                finishArchiveSendPreparation(attempt)
                releaseSendPreparation(threadID: threadID)
            }
            do {
                let capture = try await prepareFolderContext(attempt, manual: manual,
                    excludingPromptMessageID: retrySource?.excludedTailPromptID, timeout: timeout)
                try validateArchiveSendPreparation(attempt)
                if manual {
                    finishArchiveSendPreparation(attempt)
                    continueAfterCompaction?()
                } else {
                    // Admission is synchronous with this last identity/revision check.
                    finishArchiveSendPreparation(attempt)
                    _ = admitDurableSend(timeout: timeout, configuration: configuration, library: library,
                        threadID: threadID, prompt: prompt, browserTarget: browserTarget,
                        folderCapture: capture, preparationIntent: attempt, retrySource: retrySource)
                }
            } catch {
                failFolderPreparation(attempt, error: error)
            }
        }
        observeFolderPreparation(attempt)
        return true
    }

    private func failFolderPreparation(_ attempt: ArchiveSendPreparation, error: Error) {
        attempt.handle?.requestCancellation()
        if let owner = attempt.owner { attempt.library.cancelRun(owner) }
        guard archiveSendPreparation === attempt else { return }
        if attempt.cancelled || (attempt.contextRejectionMessage == nil && error is CancellationError) {
            state = .idle
        } else {
            state = .failed
            if let failure = error as? MemoryPreparationFailure, case .newestMessageTooLarge = failure {
                errorMessage = failure.errorDescription
                return
            }
            errorMessage = (attempt.contextRejectionMessage ?? Self.memoryPreparationMessage(error, configuration: attempt.configuration)) +
                (attempt.configuration.provider.kind.isSubscription ? " Your prompt has been kept." :
                    " Your prompt has been kept. Retry to continue preparing conversation memory.")
        }
    }

    private func prepareFolderContext(_ attempt: ArchiveSendPreparation, manual: Bool = false,
        excludingPromptMessageID: UUID? = nil, timeout: Duration?) async throws -> NativeChatFolderContextCapture {
        let library = attempt.library
        guard let thread = library.thread(id: attempt.threadID) else { throw MemoryPreparationFailure.changed }
        let configuration = attempt.configuration
        let planningPrompt = manual && attempt.prompt.isEmpty ? "Continue." : attempt.prompt
        let summaryBudget = try archiveSummaryBudget(configuration)
        let dispatch = NativeChatContextAccounting.Dispatch(requestID: attempt.id,
            providerID: configuration.provider.providerId, modelID: configuration.provider.modelId)
        let policy = configuration.provider.kind.isSubscription ? nil :
            try NativeChatContextBudgetPolicy.resolve(configuration.chatPlanningContextCapacity, purpose: .conversation,
                providerMaximumOutputTokens: configuration.providerMaximumOutputTokens,
                localGenerationOutputAllowanceTokens: configuration.maximumTurnOutputTokens,
                requestedOutputOverrideTokens: configuration.requestedOutputOverrideTokens)
        if let policy, (planningPrompt.utf8.count + 3) / 4 > policy.modelInputAllowance {
            throw MemoryPreparationFailure.newestMessageTooLarge
        }
        _ = try preflightFolderContext(history: [], prompt: planningPrompt,
            configuration: configuration, dispatch: dispatch, policy: policy)
        var maximumMessages = NativeRuntimeProtocolV1.maximumHistoryMessages
        var rounds = 0
        var previousUncoveredCount: Int?
        while true {
            try validateArchiveSendPreparation(attempt)
            let capture: NativeChatFolderContextCapture
            do {
                capture = try await library.captureFolderContext(threadID: attempt.threadID,
                    expectedRevision: thread.revision, maximumMessages: maximumMessages,
                    maximumUTF8Bytes: NativeChatContextBudget.maximumUTF8Bytes)
            } catch NativeChatContextPlanningError.contextTooLarge where maximumMessages > 1 {
                maximumMessages /= 2
                continue
            }
            try validateArchiveSendPreparation(attempt)
            if let previousUncoveredCount, capture.uncoveredMessageCount >= previousUncoveredCount {
                throw MemoryPreparationFailure.noProgress
            }
            previousUncoveredCount = capture.uncoveredMessageCount
            if (!manual || rounds > 0), !capture.hasMore {
                do {
                    let planned = try planFolderContext(capture, thread: thread, prompt: planningPrompt,
                        configuration: configuration, dispatch: dispatch,
                        excludingPromptMessageID: excludingPromptMessageID)
                    let plannedHistory = try planned.history()
                    let rawMessageCount = capture.messages.count - (excludingPromptMessageID == nil ? 0 : 1)
                    let shouldCompact = !manual && rawMessageCount > Self.recentRawMessageCount &&
                        policy.map { Self.admitsProactiveCompaction(configuration) &&
                            Self.reachedCompactionThreshold(history: plannedHistory,
                                prompt: planningPrompt, budget: $0.budget) } == true
                    if !shouldCompact { return capture }
                } catch NativeChatContextPlanningError.contextTooLarge {
                    // A shorter tail can fit after rolling the next prefix.
                } catch NativeChatRequestHistoryProjector.Failure.contextTooLarge {
                } catch NativeChatRequestHistoryProjector.Failure.requestFrameTooLarge {
                } catch NativeRuntimeError.invalidRequest("The conversation is too large.") {
                }
            }
            // Each published checkpoint must reduce the exact uncovered count.
            // Work is finite without a fixed number of user-visible retries.
            guard !configuration.provider.kind.isSubscription else {
                throw NativeRuntimeError.invalidRequest("This conversation exceeds Fusion's request limit. Start a new chat to continue; nothing was sent.")
            }
            beginArchiveSummaryAdvancement(attempt)
            var count = capture.messages.count
            if let excluded = excludingPromptMessageID, !capture.hasMore {
                guard capture.messages.last?.id == excluded, capture.messages.last?.role == .user else {
                    throw NativeChatRequestHistoryProjector.Failure.invalidPromptReference
                }
                count -= 1
            }
            // Keep a recent raw tail when possible. If it still cannot fit, the
            // next round advances the same exact prefix without losing a turn.
            if !capture.hasMore, count > Self.recentRawMessageCount { count -= Self.recentRawMessageCount }
            var selected: (NativeChatFolderContextCapture, NativeRuntimeGenerateRequest)?
            while count > 0 {
                let prefix = try await library.captureFolderContext(threadID: attempt.threadID,
                    expectedRevision: thread.revision, maximumMessages: count,
                    maximumUTF8Bytes: NativeChatContextBudget.maximumUTF8Bytes)
                try validateArchiveSendPreparation(attempt)
                guard !prefix.messages.isEmpty,
                      !prefix.messages.contains(where: { $0.id == excludingPromptMessageID }) else {
                    throw MemoryPreparationFailure.noProgress
                }
                do {
                    let history = try NativeChatContextAssembly.folderHistory(prefix,
                        prompt: NativeChatSummaryPrefixPlanner.instruction, budget: summaryBudget,
                        maximumMessageUTF16Units: NativeRuntimeProtocolV1.maximumPromptCharacters,
                        compactToolOutput: true)
                    guard NativeChatContextBudgetPolicy.fits(history: history,
                        prompt: NativeChatSummaryPrefixPlanner.instruction, budget: summaryBudget) else {
                        throw NativeChatContextPlanningError.contextTooLarge
                    }
                    let request = try archiveSummaryRequest(prompt: NativeChatSummaryPrefixPlanner.instruction,
                        history: history, configuration: configuration,
                        timeout: min(timeout ?? .seconds(120), try remainingArchiveSummaryTime(attempt)),
                        maximumOutputTokens: archiveSummaryOutputTokens(configuration))
                    try Self.preflightDurableHistory(request)
                    selected = (prefix, request)
                    break
                } catch NativeChatContextPlanningError.contextTooLarge {
                    count = min(count - 1, prefix.messages.count - 1)
                } catch NativeChatRequestHistoryProjector.Failure.requestFrameTooLarge {
                    count = min(count - 1, prefix.messages.count - 1)
                } catch NativeChatRequestHistoryProjector.Failure.contextTooLarge {
                    count = min(count - 1, prefix.messages.count - 1)
                }
            }
            rounds += 1
            toolActivity = "Summarizing earlier messages, step \(rounds)"
            let prefix: NativeChatFolderContextCapture
            let summary: String
            if let selected {
                prefix = selected.0
                summary = try await runArchiveSummaryRequest(attempt, request: selected.1, library: library).text
            } else {
                prefix = try await library.captureFolderContext(threadID: attempt.threadID,
                    expectedRevision: thread.revision, maximumMessages: 1,
                    maximumUTF8Bytes: NativeChatContextBudget.maximumUTF8Bytes)
                try validateArchiveSendPreparation(attempt)
                guard prefix.messages.count == 1,
                      prefix.messages[0].id != excludingPromptMessageID else { throw MemoryPreparationFailure.noProgress }
                summary = try await runFolderScalarSummary(attempt, capture: prefix, timeout: timeout)
            }
            try validateArchiveSendPreparation(attempt)
            try validateArchiveSummaryPublicationDeadline(attempt)
            try await library.commitFolderContext(prefix, summary: summary,
                createdAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000))
            try validateArchiveSendPreparation(attempt)
            attempt.compactedMessageCount += prefix.messages.count
            refreshFromLibrary()
            scheduleArchiveSummaryDeadline(attempt, deadline: ContinuousClock.now.advanced(by:
                configuration.provider.kind.isSubscription ? subscriptionPreparationTimeout : .seconds(240)))
        }
    }

    /// Fragment only the first uncovered message. Intermediate summaries are
    /// transient; its full source cursor publishes only after every fragment.
    private func runFolderScalarSummary(_ attempt: ArchiveSendPreparation,
        capture: NativeChatFolderContextCapture,
        timeout: Duration?) async throws -> String {
        let configuration = attempt.configuration
        let resolution = try NativeChatContextBudgetPolicy.resolve(configuration.contextCapacity)
        let outputTokens = try archiveSummaryOutputTokens(configuration)
        guard let original = capture.messages.first else { throw MemoryPreparationFailure.noProgress }
        let projected = try NativeChatRequestHistoryProjector.scalarSource(
            from: capture.contextThread, messageID: original.id, compactToolOutput: true)
        var projectedContents: [UUID: String] = [:]
        if original.role == .user,
           projected.count != 1 || projected.first?.content != original.content {
            projectedContents[original.id] = projected.map {
                "Source role: \($0.role.rawValue)\n\($0.content)"
            }.joined(separator: "\n\n")
        }
        let program = try NativeChatArchiveScalarSummaryProgram(messages: capture.messages,
            previousSummary: capture.priorCheckpoint?.summary, projectedContents: projectedContents,
            limits: .init(budget: resolution.budget, contextCapacityTokens: resolution.capacity.limit,
                outputReserveTokens: outputTokens, framingReserveTokens: resolution.framingReserve,
                fixedWireOverheadBytes: Self.scalarWireOverhead(configuration: configuration, outputTokens: outputTokens)))
        var cursor = program.initialCursor
        while let fragment = try program.request(for: cursor) {
            try validateArchiveSendPreparation(attempt)
            let request = try archiveSummaryRequest(prompt: fragment.prompt, history: fragment.history,
                configuration: configuration,
                timeout: min(timeout ?? .seconds(120), try remainingArchiveSummaryTime(attempt)),
                maximumOutputTokens: fragment.maximumOutputTokens)
            let completed = try await runArchiveSummaryRequest(attempt, request: request, library: attempt.library)
            try validateArchiveSendPreparation(attempt)
            cursor = try program.advance(cursor, output: completed.text, finishReason: "stop")
            scheduleArchiveSummaryDeadline(attempt, deadline: ContinuousClock.now.advanced(by:
                configuration.provider.kind.isSubscription ? subscriptionPreparationTimeout : .seconds(240)))
        }
        guard cursor.completedFragmentCount == program.fragments.count,
              let summary = cursor.summary else { throw MemoryPreparationFailure.noProgress }
        return summary
    }

    private func validateArchiveSendPreparation(_ attempt: ArchiveSendPreparation) throws {
        try Task.checkCancellation()
        try requireProjectSendAccess()
        guard archiveSendPreparation === attempt, !attempt.cancelled,
              library === attempt.library, selectedThreadID == attempt.threadID,
              selectionGeneration == attempt.generation,
              state == .preparing(requestID: attempt.id),
              sendInput.utf8.elementsEqual(attempt.rawDraft.utf8),
              sameMemoryConfiguration(try configuration?() ?? NativeModelConfiguration(provider: provider),
                                      attempt.configuration) else {
            throw MemoryPreparationFailure.changed
        }
        if let source = attempt.retrySource { try validateSameChatRetrySource(source, library: attempt.library) }
        if attempt.pending != nil || attempt.validatesTargetIntent { try validateArchiveTargetIntent(attempt) }
    }

    private func validateArchiveTargetIntent(_ attempt: ArchiveSendPreparation) throws {
        guard fileAssistance === attempt.fileIntentOwner else { throw MemoryPreparationFailure.changed }
        if let intent = attempt.fileIntent {
            guard attempt.fileIntentOwner?.matchesPreparationIntent(intent) == true else {
                throw MemoryPreparationFailure.changed
            }
        }
        let current = fileAssistance?.contextPresentation == nil && attempt.configuration.admitsWorkspaceBinding
            ? try workspaceBinding?()?.configuration : nil
        guard current == attempt.workspaceIntent,
              attempt.workspaceIntentFence.map({ fence in
                  attempt.workspaceIntent.map { fence.authorize(grantID: $0.grantId) } == true
              }) ?? true else { throw MemoryPreparationFailure.changed }
    }

    private func cancelArchiveSendPreparation() {
        guard let attempt = archiveSendPreparation else { return }
        attempt.cancelled = true
        attempt.handle?.requestCancellation()
        if let owner = attempt.owner { library?.cancelRun(owner) }
        attempt.task?.cancel()
        attempt.deadlineTask?.cancel()
        state = .cancelling(requestID: attempt.id)
        toolActivity = "Stopping conversation memory preparation…"
    }

    private func finishArchiveSendPreparation(_ attempt: ArchiveSendPreparation) {
        attempt.deadlineTask?.cancel(); attempt.deadlineTask = nil
        attempt.configurationCancellation.clear()
        guard archiveSendPreparation === attempt else { return }
        finishCompactionPresentation(threadID: attempt.threadID, generation: attempt.generation,
            messageCount: attempt.compactedMessageCount)
        archiveSendPreparation = nil
        attempt.task = nil
        toolActivity = nil
        if state == .preparing(requestID: attempt.id) ||
            state == .cancelling(requestID: attempt.id) { state = .idle }
    }

    /// Bounds summary work and binds it to the exact model configuration, as
    /// ordinary memory preparation does. Any provider/connection change
    /// cancels the original task, which revokes an in-flight publication.
    private func beginArchiveSummaryAdvancement(_ attempt: ArchiveSendPreparation) {
        guard attempt.summaryDeadline == nil else { return }
        beginCompactionPresentation(threadID: attempt.threadID, generation: attempt.generation)
        let timeout = attempt.configuration.provider.kind.isSubscription
            ? subscriptionPreparationTimeout : .seconds(240)
        toolActivity = "Preparing conversation summary…"
        scheduleArchiveSummaryDeadline(attempt, deadline: ContinuousClock.now.advanced(by: timeout))
    }

    private func scheduleArchiveSummaryDeadline(
        _ attempt: ArchiveSendPreparation, deadline: ContinuousClock.Instant
    ) {
        attempt.deadlineTask?.cancel()
        attempt.summaryDeadline = deadline
        attempt.deadlineTask = Task { [weak self, weak attempt] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, let self, let attempt,
                  archiveSendPreparation === attempt, attempt.summaryDeadline == deadline else { return }
            cancelArchiveSendPreparation()
            errorMessage = MemoryPreparationFailure.limit.localizedDescription
        }
    }

    private func archiveSummaryOutputTokens(_ configuration: NativeModelConfiguration) throws -> Int {
        if configuration.provider.kind.isSubscription {
            return try NativeSubscriptionRequestContract.summaryOutputTokens()
        }
        let policy = try NativeChatContextBudgetPolicy.resolve(configuration.contextCapacity)
        return configuration.provider.kind == .litellm && NativeQwenContextNegotiation.supportsModel(configuration.provider.modelId)
            ? min(policy.maximumOutputTokens, 1536)
            : policy.maximumOutputTokens
    }

    private func archiveSummaryRequest(prompt: String, history: [NativeChatHistoryMessage],
        configuration: NativeModelConfiguration, timeout: Duration,
        maximumOutputTokens: Int) throws -> NativeRuntimeGenerateRequest {
        guard !configuration.provider.kind.isSubscription else { throw MemoryPreparationFailure.unavailable }
        return try NativeRuntimeGenerateRequest(prompt: prompt, history: history, provider: configuration.provider,
            timeout: timeout, maximumOutputTokens: maximumOutputTokens, inferenceProfile: .contextSummary,
            apiKey: configuration.apiKey)
    }

    /// A delayed cancellation task cannot authorize a new checkpoint after the
    /// preparation deadline. Previously committed prefixes remain valid.
    private func validateArchiveSummaryPublicationDeadline(_ attempt: ArchiveSendPreparation) throws {
        guard let deadline = attempt.summaryDeadline else { throw MemoryPreparationFailure.limit }
        try Self.validateSubscriptionSummaryTimeRemaining(
            ContinuousClock.now.duration(to: deadline), startingRequest: false)
    }

    static func validateSubscriptionSummaryTimeRemaining(_ remaining: Duration, startingRequest: Bool) throws {
        // Native requests require at least one second; a completed result only
        // needs to arrive before the actual preparation deadline.
        guard startingRequest ? remaining >= .seconds(1) : remaining > .zero else {
            throw MemoryPreparationFailure.limit
        }
    }

    private func remainingArchiveSummaryTime(_ attempt: ArchiveSendPreparation) throws -> Duration {
        try validateArchiveSendPreparation(attempt)
        guard let deadline = attempt.summaryDeadline else { throw MemoryPreparationFailure.limit }
        let remaining = ContinuousClock.now.duration(to: deadline)
        try Self.validateSubscriptionSummaryTimeRemaining(remaining, startingRequest: true)
        return remaining
    }

    /// The scalar program budgets the text portion of an authenticated frame.
    /// Measure the real provider and credential envelope with the widest
    /// two-message history shape, then account for its base64 framing. Every
    /// actual request is independently preflighted before reserving a run.
    static func scalarWireOverhead(
        configuration: NativeModelConfiguration, outputTokens: Int
    ) throws -> Int {
        if configuration.provider.kind.isSubscription {
            // The scalar program's encoded text envelope is capped below 64KiB.
            // Codex's one-level JSON transcript has a 128KiB cap. Claude nests
            // that JSON once (at most another escaping expansion) in a 1MiB
            // frame. Reserve wrapper space here and preflight every real payload.
            return 512
        }
        struct TextEnvelope: Encodable {
            let prompt: String
            let history: [NativeChatHistoryMessage]
        }
        let history = [NativeChatHistoryMessage(role: .assistant, content: "x"),
                       NativeChatHistoryMessage(role: .user, content: "x")]
        let probe = try NativeRuntimeGenerateRequest(
            requestID: UUID().uuidString.lowercased(),
            prompt: NativeChatArchiveScalarSummaryProgram.instruction,
            history: history, provider: configuration.provider, timeout: .seconds(120),
            maximumOutputTokens: outputTokens, inferenceProfile: .contextSummary,
            fileAssistance: nil, apiKey: configuration.apiKey, workspace: nil,
            subscriptionConnectionID: nil)
        let payload = try NativeRuntimeWireCodec.generate(probe)
        let frame = try NativeRuntimeWireCodec.authenticatedRequest(
            payload: payload, sessionKey: Data(repeating: 0, count: 32),
            sessionID: NativeRuntimeWireCodec.base64URL(Data(repeating: 0, count: 32)),
            sequence: NativeRuntimeProtocolV1.maximumSafeSequence)
        let textBytes = try JSONEncoder().encode(TextEnvelope(prompt: probe.prompt, history: history)).count
        let payloadOverhead = payload.count - textBytes
        let frameOverhead = frame.count - NativeRuntimeWireCodec.base64URL(payload).utf8.count
        let frameLimit = NativeRuntimeProtocolV1.maximumGeneralRequestFrameBytes
        // Three payload bytes can require four base64 bytes. Leave a small
        // cushion for envelope variation; the runtime's exact preflight still
        // decides admission for each generated request.
        let payloadAllowance = max(0, (frameLimit - frameOverhead - 4) / 4 * 3)
        let textAllowance = max(0, payloadAllowance - payloadOverhead - 8)
        return frameLimit - textAllowance
    }

    private func runArchiveSummaryRequest(
        _ attempt: ArchiveSendPreparation,
        request: NativeRuntimeGenerateRequest,
        library: NativeChatLibraryService
    ) async throws -> NativeChatSummaryResponseAccumulator.VerifiedCompletion {
        try Self.preflightDurableHistory(request)
        _ = try remainingArchiveSummaryTime(attempt)
        guard runtime.supportsPreparedRuns(for: request) else { throw MemoryPreparationFailure.unavailable }
        let owner = NativeChatRunOwner(paneID: paneID, threadID: attempt.threadID,
            selectionGeneration: attempt.generation, requestID: request.requestID)
        var handle: NativePreparedRuntimeRun?
        try library.reserveRun(owner) {
            if request.isSubscriptionSummary {
                attempt.summaryAdmissions += 1
                if self.subscriptionDispatchGroup?.id == attempt.dispatchGroupID,
                   self.subscriptionDispatchGroup?.threadID == attempt.threadID,
                   self.subscriptionDispatchGroup?.selectionGeneration == attempt.generation {
                    self.subscriptionDispatchGroup?.summaryAdmissions = attempt.summaryAdmissions
                }
            }
            let prepared = try self.runtime.prepareRun(for: request, toolHandler: nil,
                subscriptionBinding: nil, workspaceBinding: nil)
            handle = prepared
            return prepared
        }
        guard let handle else { throw MemoryPreparationFailure.unavailable }
        registerSubscriptionDispatch(handle, request: request, owner: owner)
        attempt.owner = owner; attempt.handle = handle
        attempt.result = nil
        let joined: Task<Void, Never>
        do {
            joined = try library.startOwnedRun(owner) { [self, attempt, library, handle] in
                var response = NativeChatSummaryResponseAccumulator(maximumBytes: request.isSubscriptionSummary
                    ? NativeSubscriptionRequestContract.maximumSummaryOutputBytes
                    : NativeChatContextCheckpoint.maximumSummaryBytes)
                do {
                    for try await event in meteredEvents(request, start: handle.events) {
                        try validateArchiveSendPreparation(attempt)
                        updateSubscriptionDispatch(handle.contextAccountingSnapshot(), owner: owner)
                        try response.accept(event)
                    }
                    try validateArchiveSendPreparation(attempt)
                    let completed = try response.finishVerified()
                    attempt.result = .success(completed)
                } catch {
                    attempt.result = .failure(error)
                    handle.requestCancellation(); library.cancelRun(owner)
                    attempt.contextRejectionMessage = await withdrawRejectedContextProof(
                        error, configuration: attempt.configuration)
                }
            }
        } catch {
            handle.requestCancellation(); library.cancelRun(owner)
            throw error
        }
        await withTaskCancellationHandler { await joined.value } onCancel: {
            handle.requestCancellation(); joined.cancel()
        }
        // Observe actual cleanup/acknowledgment; the deadline cancels the
        // continuation, never fabricates release.
        while true {
            let settled = await library.drain(threadID: owner.threadID)
            try validateArchiveSendPreparation(attempt)
            if settled, !library.isCurrent(owner), library.runtimeCleanupState(threadID: owner.threadID) == nil,
               library.canStartRun(threadID: owner.threadID) { break }
            if library.runtimeCleanupState(threadID: owner.threadID) == .ownershipUnknown {
                throw NativeChatLibraryServiceError.runtimeCleanupUnknown
            }
            toolActivity = "Finalizing conversation summary…"
            try await Task.sleep(for: .milliseconds(100))
            try validateArchiveSendPreparation(attempt)
        }
        attempt.owner = nil; attempt.handle = nil
        updateSubscriptionDispatch(handle.contextAccountingSnapshot(), owner: owner)
        guard let completed = try attempt.result?.get() else { throw NativeRuntimeError.malformedResponse }
        return completed
    }

    /// A continuation identity outlives each individual summary runtime owner.
    /// It holds no workspace authority and never represents a canonical execution.
    private final class MemoryPreparation {
        let id = UUID().uuidString.lowercased()
        let source: NativeChatSummarySource
        let generation: UInt64
        let configuration: NativeModelConfiguration
        let rawDraft: String
        let prompt: String
        let excludedPromptID: UUID?
        let manual: Bool
        var cancelled = false
        var task: Task<Void, Never>?
        var deadlineTask: Task<Void, Never>?
        var owner: NativeChatRunOwner?
        var handle: NativePreparedRuntimeRun?
        var result: Result<String, Error>?
        var compactedMessageCount = 0
        // The observer may cancel this attempt when its proof is withdrawn.
        var contextRejectionMessage: String?
        let configurationCancellation = NativeChatMemoryCancellation()

        init(source: NativeChatSummarySource, generation: UInt64, configuration: NativeModelConfiguration,
             rawDraft: String, prompt: String, excludedPromptID: UUID?, manual: Bool = false) {
            self.source = source; self.generation = generation; self.configuration = configuration
            self.rawDraft = rawDraft; self.prompt = prompt; self.excludedPromptID = excludedPromptID
            self.manual = manual
        }
    }

    private enum MemoryPreparationFailure: LocalizedError {
        case unavailable, noProgress, limit, changed, newestMessageTooLarge
        var errorDescription: String? {
            switch self {
            case .unavailable: "This connection cannot safely prepare conversation memory. Your prompt has been kept."
            case .noProgress: "Conversation memory could not fit this model's context. Increase its context limit or shorten the prompt, then try again."
            case .limit: "Memory preparation reached its limit. Saved memory and your prompt have been kept; try again to continue."
            case .changed: "Memory preparation stopped because the conversation or model changed. Your prompt has been kept."
            case .newestMessageTooLarge: "This message alone exceeds the model’s input budget. Shorten it and send again."
            }
        }
    }

    private static func memoryPreparationMessage(_ error: Error, configuration: NativeModelConfiguration) -> String {
        if !configuration.provider.kind.isSubscription, configuration.provider.kind.publicAPIEndpoint == nil,
           let failure = error as? MemoryPreparationFailure, case .noProgress = failure {
            return "Conversation memory still does not fit this model. Use Compact, then send again, or lower the reply limit."
        }
        return message(error)
    }

    private func plannedMemoryContext(thread: NativeChatThreadRecord, prompt: String,
                                      configuration: NativeModelConfiguration, excludingPromptMessageID: UUID?) throws
        -> NativeChatContextPlan? {
        let planned = planContext(thread: thread, prompt: prompt, configuration: configuration,
            dispatch: .init(requestID: "memory-preflight", providerID: configuration.provider.providerId,
                            modelID: configuration.provider.modelId), excludingPromptMessageID: excludingPromptMessageID)
        _ = try planned.history()
        return planned.plan
    }

    private static let recentRawMessageCount = 8

    /// Compaction reduces input; it does not grant a larger context window.
    /// Local routes must keep compacting after restart without a live witness.
    private static func admitsProactiveCompaction(_ configuration: NativeModelConfiguration) -> Bool {
        configuration.contextCapacity?.source == .liveProven ||
            (!configuration.provider.kind.isSubscription && configuration.provider.kind.publicAPIEndpoint == nil)
    }

    /// Planning threshold only. The final assembled request must still pass
    /// its independent native and provider-body preflights before dispatch.
    private static func reachedCompactionThreshold(history: [NativeChatHistoryMessage],
        prompt: String, budget: NativeChatContextBudget) -> Bool {
        let measurement = NativeChatContextMeasurements(contents: [prompt] + history.map(\.content))
        return measurement.estimatedInputTokens * 100 >= budget.maximumEstimatedInputTokens * 85
    }

    /// A proactive legacy checkpoint may consume only an older complete prefix.
    /// Existing checkpoint coverage does not suppress a later threshold crossing.
    private func proactiveMemoryBoundary(plan: NativeChatContextPlan, thread: NativeChatThreadRecord,
        configuration: NativeModelConfiguration, prompt: String, excludingPromptMessageID: UUID?) -> UUID? {
        guard configuration.contextCapacity?.source == .liveProven,
              Self.reachedCompactionThreshold(history: plan.history, prompt: prompt, budget: plan.budget) else { return nil }
        let end = thread.messages.count - (excludingPromptMessageID == nil ? 0 : 1)
        guard end > Self.recentRawMessageCount else { return nil }
        let indices = Dictionary(uniqueKeysWithValues: thread.messages.enumerated().map { ($0.element.id, $0.offset) })
        let coveredBoundary = plan.checkpoint.flatMap { indices[$0.throughMessageID] } ?? -1
        for boundary in stride(from: end - Self.recentRawMessageCount - 1, through: 0, by: -1) {
            guard boundary > coveredBoundary, thread.messages[boundary].role == .assistant else { continue }
            let splitsExecution = thread.executions.contains { execution in
                guard execution.status == .complete, let user = indices[execution.userMessageID],
                      let assistantID = execution.assistantMessageID, let assistant = indices[assistantID] else { return false }
                return user <= boundary && assistant > boundary
            }
            if !splitsExecution { return thread.messages[boundary].id }
        }
        return nil
    }

    private func needsMemoryPreparation(thread: NativeChatThreadRecord, prompt: String,
                                        configuration: NativeModelConfiguration, excludingPromptMessageID: UUID? = nil) throws -> Bool {
        guard !configuration.provider.kind.isSubscription,
              let plan = try plannedMemoryContext(thread: thread, prompt: prompt, configuration: configuration,
                                                  excludingPromptMessageID: excludingPromptMessageID) else { return false }
        let coverage = try NativeChatContextCoverage(plan: plan, thread: thread,
                    excludingPromptMessageID: excludingPromptMessageID)
        return coverage.hasUncoveredOmissions || proactiveMemoryBoundary(plan: plan, thread: thread,
            configuration: configuration, prompt: prompt, excludingPromptMessageID: excludingPromptMessageID) != nil
    }

    private func beginMemoryPreparation(library: NativeChatLibraryService, threadID: UUID, prompt: String,
                                         configuration: NativeModelConfiguration, excludingPromptMessageID: UUID? = nil,
                                         manual: Bool = false) throws
        -> MemoryPreparation {
        let attempt = MemoryPreparation(source: try library.captureSummarySource(threadID: threadID),
            generation: selectionGeneration, configuration: configuration, rawDraft: sendInput,
            prompt: prompt, excludedPromptID: excludingPromptMessageID, manual: manual)
        memoryPreparation = attempt
        state = .preparing(requestID: attempt.id)
        activeProvider = configuration.provider
        errorMessage = nil; streamingResponse = ""; toolActivity = "Preparing conversation memory…"
        beginCompactionPresentation(threadID: threadID, generation: attempt.generation)
        // Bounds work, not physical cleanup: original owners remain in the library.
        attempt.deadlineTask = Task { [weak self, weak attempt] in
            do { try await Task.sleep(for: .seconds(240)) } catch { return }
            guard let self, let attempt, memoryPreparation === attempt else { return }
            cancelMemoryPreparation()
            errorMessage = MemoryPreparationFailure.limit.localizedDescription
        }
        return attempt
    }

    enum CompactionStatus: Equatable {
        case compacting
        case compacted(messageCount: Int)
    }

    private struct CompactionPresentation {
        let threadID: UUID
        let generation: UInt64
        let status: CompactionStatus
    }
    private var compactionPresentation: CompactionPresentation?

    var compactionStatus: CompactionStatus? {
        if let rejoinedRun { return rejoinedRun.compactionStatus }
        guard let presentation = compactionPresentation,
              selectedThreadID == presentation.threadID, selectionGeneration == presentation.generation else { return nil }
        return presentation.status
    }

    private func beginCompactionPresentation(threadID: UUID, generation: UInt64) {
        compactionPresentation = .init(threadID: threadID, generation: generation, status: .compacting)
    }

    private func finishCompactionPresentation(threadID: UUID, generation: UInt64, messageCount: Int) {
        guard compactionPresentation?.threadID == threadID,
              compactionPresentation?.generation == generation,
              compactionPresentation?.status == .compacting else { return }
        compactionPresentation = messageCount > 0
            ? .init(threadID: threadID, generation: generation, status: .compacted(messageCount: messageCount)) : nil
    }

    /// The caller retains normal workspace send/review admission. This continuation
    /// is single-use and cannot replace a changed composer or acquire tool access.
    @discardableResult
    func compactAndContinue(_ continueSend: @escaping @MainActor () -> Void) -> Bool {
        guard hasComposerInput else { return compactNow() }
        guard canSend else { return false }
        return beginManualCompaction(continueSend: continueSend)
    }

    /// Reuse the writer's checkpoint path without creating a pending chat turn.
    @discardableResult
    func compactNow() -> Bool { beginManualCompaction(continueSend: nil) }

    private func beginManualCompaction(continueSend: (@MainActor () -> Void)?) -> Bool {
        if let message = projectSendBlock() { errorMessage = message; return false }
        guard !isRunning, state != .closed, folderThreadIsHydrated,
              let library, library.canMutate,
              let threadID = selectedThreadID,
              library.canStartRun(threadID: threadID) else { return false }
        do {
            let selected = try configuration?() ?? NativeModelConfiguration(provider: provider)
            guard !selected.provider.kind.isSubscription else { return false }
            let generation = selectionGeneration, queuedRevision = draftRevision
            let queuedDraft = draft, queuedAttachments = composerAttachments
            let fileOwner = fileAssistance
            let fileIntent = continueSend == nil ? nil : try fileOwner?.capturePreparationIntent(scope: assistanceScope)
            var continuationAvailable = continueSend != nil
            let continuation: @MainActor () -> Void = { [weak self, weak library] in
                guard continuationAvailable else { return }
                continuationAvailable = false
                guard let self, let library, !Task.isCancelled, self.library === library,
                      self.selectedThreadID == threadID, self.selectionGeneration == generation,
                      self.draftRevision == queuedRevision, self.draft.utf8.elementsEqual(queuedDraft.utf8),
                      self.composerAttachments == queuedAttachments, self.fileAssistance === fileOwner,
                      fileIntent.map({ fileOwner?.matchesPreparationIntent($0) == true }) ?? true,
                      self.canSend else { return }
                do {
                    guard self.sameMemoryConfiguration(try self.configuration?() ?? NativeModelConfiguration(provider: self.provider),
                                                       selected) else { return }
                } catch { return }
                continueSend?()
            }
            if library.usesFolderStorage {
                beginSubscriptionDispatchGroup(provider: selected.provider.kind)
                return try beginFolderSendPreparation(library: library, threadID: threadID,
                    prompt: composerPrompt, configuration: selected, browserTarget: nil, timeout: nil, manual: true,
                    continueAfterCompaction: continuation)
            }
            guard !selected.provider.kind.isSubscription else { return false }
            let attempt = try beginMemoryPreparation(library: library, threadID: threadID,
                prompt: continueSend == nil ? "" : composerPrompt, configuration: selected, manual: true)
            memoryTask = Task { [self, library, attempt] in
                if await prepareMemory(attempt, library: library, timeout: nil) {
                    do {
                        try validateMemoryPreparation(attempt, library: library)
                        finishMemoryPreparation(attempt)
                        continuation()
                    } catch {
                        if memoryPreparation === attempt { state = .failed; errorMessage = Self.message(error) }
                    }
                }
                finishMemoryPreparation(attempt)
            }
            attempt.task = memoryTask
            return true
        } catch {
            errorMessage = Self.message(error)
            state = .failed
            return false
        }
    }

    private func sameMemoryConfiguration(_ lhs: NativeModelConfiguration, _ rhs: NativeModelConfiguration) -> Bool {
        func same(_ a: String?, _ b: String?) -> Bool {
            switch (a, b) { case (nil, nil): true
            case (.some(let a), .some(let b)): a.utf8.elementsEqual(b.utf8)
            default: false }
        }
        return lhs.provider.kind == rhs.provider.kind &&
            same(lhs.provider.providerId, rhs.provider.providerId) && same(lhs.provider.modelId, rhs.provider.modelId) &&
            same(lhs.provider.baseUrl, rhs.provider.baseUrl) && same(lhs.apiKey, rhs.apiKey) &&
            same(lhs.subscriptionConnectionID, rhs.subscriptionConnectionID) &&
            same(lhs.reasoningEffort, rhs.reasoningEffort) &&
            lhs.contextCapacity == rhs.contextCapacity &&
            lhs.supportsFunctionCalling == rhs.supportsFunctionCalling &&
            lhs.contextProofScope == rhs.contextProofScope &&
            lhs.maximumTurnOutputTokens == rhs.maximumTurnOutputTokens &&
            lhs.providerMaximumOutputTokens == rhs.providerMaximumOutputTokens &&
            lhs.requestedOutputOverrideTokens == rhs.requestedOutputOverrideTokens &&
            lhs.supportsSubscriptionWorkspaceReads == rhs.supportsSubscriptionWorkspaceReads &&
            lhs.supportsSubscriptionWorkspaceMutations == rhs.supportsSubscriptionWorkspaceMutations &&
            lhs.supportsSubscriptionWorkspaceCommands == rhs.supportsSubscriptionWorkspaceCommands
    }

    private func validateMemoryPreparation(_ attempt: MemoryPreparation, library: NativeChatLibraryService) throws {
        try Task.checkCancellation()
        try requireProjectSendAccess()
        guard memoryPreparation === attempt, !attempt.cancelled, self.library === library,
              selectedThreadID == attempt.source.thread.id, selectionGeneration == attempt.generation,
              state == .preparing(requestID: attempt.id), sendInput.utf8.elementsEqual(attempt.rawDraft.utf8),
              library.isCurrentSummarySource(attempt.source),
              sameMemoryConfiguration(try configuration?() ?? NativeModelConfiguration(provider: provider),
                                      attempt.configuration) else { throw MemoryPreparationFailure.changed }
    }

    private func cancelMemoryPreparation() {
        guard let attempt = memoryPreparation else { return }
        attempt.cancelled = true
        attempt.handle?.requestCancellation()
        if let owner = attempt.owner { library?.cancelRun(owner) }
        attempt.task?.cancel()
        attempt.deadlineTask?.cancel()
        state = .cancelling(requestID: attempt.id)
        toolActivity = "Stopping memory preparation…"
    }

    private func finishMemoryPreparation(_ attempt: MemoryPreparation) {
        attempt.deadlineTask?.cancel(); attempt.deadlineTask = nil; attempt.task = nil
        attempt.configurationCancellation.clear()
        guard memoryPreparation === attempt else { return }
        finishCompactionPresentation(threadID: attempt.source.thread.id, generation: attempt.generation,
            messageCount: attempt.compactedMessageCount)
        memoryPreparation = nil; memoryTask = nil; toolActivity = nil
        if state == .preparing(requestID: attempt.id) || state == .cancelling(requestID: attempt.id) { state = .idle }
    }

    private func prepareMemory(_ attempt: MemoryPreparation, library: NativeChatLibraryService, timeout: Duration?) async -> Bool {
        do {
            attempt.configurationCancellation.install(attempt.task)
            let cancellation = attempt.configurationCancellation
            // Production model configuration reads Observable provider/connection
            // stores. Any mutation cancels the original outer task synchronously;
            // enrolled publication then revokes its physical-write authorization.
            withObservationTracking { _ = try? configurationForObservation?() } onChange: { cancellation.cancel() }
            try validateMemoryPreparation(attempt, library: library)
            let policy = try NativeChatContextBudgetPolicy.resolve(attempt.configuration.contextCapacity)
            for _ in 0..<4 {
                try validateMemoryPreparation(attempt, library: library)
                guard let plan = try plannedMemoryContext(thread: attempt.source.thread, prompt: attempt.prompt,
                    configuration: attempt.configuration, excludingPromptMessageID: attempt.excludedPromptID) else {
                    throw MemoryPreparationFailure.noProgress
                }
                let before = try NativeChatContextCoverage(plan: plan, thread: attempt.source.thread,
                    excludingPromptMessageID: attempt.excludedPromptID)
                let proactiveBoundary = proactiveMemoryBoundary(plan: plan, thread: attempt.source.thread,
                    configuration: attempt.configuration, prompt: attempt.prompt, excludingPromptMessageID: attempt.excludedPromptID)
                if before.isFullyCovered && !attempt.manual && proactiveBoundary == nil { return true }
                guard let chunk = try NativeChatSummaryPrefixPlanner().plan(thread: attempt.source.thread,
                    previousCheckpoint: plan.checkpoint, excludingPromptMessageID: attempt.excludedPromptID,
                    maximumThroughMessageID: before.isFullyCovered && !attempt.manual ? proactiveBoundary : nil,
                    budget: policy.budget) else { throw MemoryPreparationFailure.noProgress }
                // Never spend a summary call on a prefix whose fixed native
                // states cannot fit even with a one-character generated summary.
                let minimumCheckpoint = try chunk.checkpoint(summary: "x", finishReason: "stop",
                    createdAtMilliseconds: 0)
                _ = try NativeChatContextPlanner().plan(thread: attempt.source.thread,
                    excludingPromptMessageID: attempt.excludedPromptID, prompt: attempt.prompt,
                    checkpoint: minimumCheckpoint,
                    budget: NativeChatContextBudgetPolicy.resolve(
                        attempt.configuration.chatPlanningContextCapacity, purpose: .conversation,
                        providerMaximumOutputTokens: attempt.configuration.providerMaximumOutputTokens,
                        localGenerationOutputAllowanceTokens: attempt.configuration.maximumTurnOutputTokens,
                        requestedOutputOverrideTokens: attempt.configuration.requestedOutputOverrideTokens).budget)
                let requestID = UUID().uuidString.lowercased()
                let summaryOutputTokens = try archiveSummaryOutputTokens(attempt.configuration)
                let request = try NativeRuntimeGenerateRequest(requestID: requestID, prompt: chunk.prompt,
                    history: chunk.history, provider: attempt.configuration.provider, timeout: min(timeout ?? NativeRuntimeProtocolV1.defaultTimeout, .seconds(120)),
                    maximumOutputTokens: summaryOutputTokens, inferenceProfile: .contextSummary, fileAssistance: nil,
                    apiKey: attempt.configuration.apiKey, workspace: nil, subscriptionConnectionID: nil)
                try Self.preflightDurableHistory(request)
                guard runtime.supportsPreparedRuns(for: request) else { throw MemoryPreparationFailure.unavailable }
                let owner = NativeChatRunOwner(paneID: paneID, threadID: attempt.source.thread.id,
                    selectionGeneration: attempt.generation, requestID: requestID)
                var handle: NativePreparedRuntimeRun?
                try library.reserveRun(owner) {
                    let prepared = try self.runtime.prepareRun(for: request, toolHandler: nil,
                        subscriptionBinding: nil, workspaceBinding: nil)
                    handle = prepared
                    return prepared
                }
                guard let handle else { throw MemoryPreparationFailure.unavailable }
                attempt.owner = owner; attempt.handle = handle; attempt.result = nil
                let joined: Task<Void, Never>
                do {
                    joined = try library.startOwnedRun(owner) { [self, attempt, library, handle] in
                        do {
                            var response = NativeChatSummaryResponseAccumulator()
                            for try await event in meteredEvents(request, start: handle.events) {
                                try validateMemoryPreparation(attempt, library: library)
                                try response.accept(event)
                            }
                            try validateMemoryPreparation(attempt, library: library)
                            attempt.result = .success(try response.finish())
                        } catch {
                            attempt.result = .failure(error)
                            handle.requestCancellation(); library.cancelRun(owner)
                            attempt.contextRejectionMessage = await withdrawRejectedContextProof(
                                error, configuration: attempt.configuration)
                        }
                    }
                } catch {
                    handle.requestCancellation(); library.cancelRun(owner)
                    throw error
                }
                // The outer continuation joins the original producer; the producer
                // never awaits this task or reserves its successor.
                await withTaskCancellationHandler { await joined.value } onCancel: {
                    handle.requestCancellation(); joined.cancel()
                }
                // A pending snapshot is not a refusal. Keep this attempt and the
                // original handle while observing actual cleanup/acknowledgment.
                // The outer deadline cancels continuation, never fabricates release.
                while true {
                    let settled = await library.drain(threadID: owner.threadID)
                    try validateMemoryPreparation(attempt, library: library)
                    if settled, !library.isCurrent(owner), library.runtimeCleanupState(threadID: owner.threadID) == nil,
                       library.canStartRun(threadID: owner.threadID) { break }
                    if library.runtimeCleanupState(threadID: owner.threadID) == .ownershipUnknown {
                        throw NativeChatLibraryServiceError.runtimeCleanupUnknown
                    }
                    toolActivity = "Finishing memory preparation…"
                    try await Task.sleep(for: .milliseconds(100))
                    try validateMemoryPreparation(attempt, library: library)
                }
                attempt.owner = nil; attempt.handle = nil
                let summary = try attempt.result?.get()
                guard let summary else { throw NativeRuntimeError.malformedResponse }
                let checkpoint = try chunk.checkpoint(summary: summary, finishReason: "stop",
                    createdAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000))
                try validateMemoryPreparation(attempt, library: library)
                try await library.recordContextCheckpoint(checkpoint, source: attempt.source)
                try validateMemoryPreparation(attempt, library: library)
                attempt.compactedMessageCount += chunk.newlyCoveredMessageIDs.count
                guard let afterPlan = try plannedMemoryContext(thread: attempt.source.thread, prompt: attempt.prompt,
                    configuration: attempt.configuration, excludingPromptMessageID: attempt.excludedPromptID),
                      afterPlan.checkpoint?.id == checkpoint.id else { throw MemoryPreparationFailure.noProgress }
                if attempt.manual { return true }
                let after = try NativeChatContextCoverage(plan: afterPlan, thread: attempt.source.thread,
                    excludingPromptMessageID: attempt.excludedPromptID)
                let reducedOmissions = after.uncoveredMessageIDs.count < before.uncoveredMessageIDs.count
                let reducedProactiveInput = before.isFullyCovered && proactiveBoundary != nil &&
                    afterPlan.measurements.estimatedInputTokens < plan.measurements.estimatedInputTokens
                guard reducedOmissions || reducedProactiveInput else { throw MemoryPreparationFailure.noProgress }
                if after.isFullyCovered && proactiveMemoryBoundary(plan: afterPlan, thread: attempt.source.thread,
                    configuration: attempt.configuration, prompt: attempt.prompt, excludingPromptMessageID: attempt.excludedPromptID) == nil { return true }
            }
            throw MemoryPreparationFailure.limit
        } catch {
            attempt.handle?.requestCancellation()
            if let owner = attempt.owner { library.cancelRun(owner) }
            // Old attempts may finish after a switch. They cannot replace new UI.
            if memoryPreparation === attempt {
                toolActivity = nil
                if attempt.cancelled || (attempt.contextRejectionMessage == nil && error is CancellationError) {
                    state = .idle
                } else {
                    state = .failed
                    errorMessage = attempt.contextRejectionMessage ?? Self.memoryPreparationMessage(error, configuration: attempt.configuration)
                }
            }
            return false
        }
    }

    private func admitDurableSend(timeout: Duration?, configuration: NativeModelConfiguration,
                                  library: NativeChatLibraryService, threadID: UUID, prompt: String,
                                  browserTarget: NativeBrowserSendTarget?,
                                  folderCapture: NativeChatFolderContextCapture? = nil,
                                  frozenPending: NativeChatPendingBeginExecution? = nil,
                                  preparationIntent: ArchiveSendPreparation? = nil,
                                  retrySource: SameChatRetry? = nil) -> Bool {
        let requestID = frozenPending?.context.owner.requestID ?? UUID().uuidString.lowercased()
        let owner = frozenPending?.context.owner ?? NativeChatRunOwner(
            paneID: paneID, threadID: threadID,
            selectionGeneration: selectionGeneration, requestID: requestID)
        let request: NativeRuntimeGenerateRequest
        let pendingBegin: NativeChatPendingBeginExecution
        let workspaceRun: NativeWorkspaceRunBinding?
        var lease: NativeFileAssistanceStore.RunLease?
        let capturedAttachments = retrySource?.attachmentRetry?.attachments ?? composerAttachments
        let picks = linkedPhoneInput == nil ? retrySource?.skills ?? skillPicks : []
        let ownsComposerPicks = linkedPhoneInput == nil && retrySource?.skills == nil
        let creatorRevision = retrySource == nil && picks.contains { $0.id == NativeSkill.creatorID }
            ? extensions?.creatorDraftRevision : nil
        var accounting: NativeChatContextAccounting?
        // Every attempt starts from no accounting, so a send that fails before it
        // is published cannot leave the previous send's numbers on screen next to
        // a failure they have nothing to do with.
        do {
            try requireProjectSendAccess()
            if let retrySource {
                try validateSameChatRetrySource(retrySource, library: library)
            }
            if let preparationIntent { try validateArchiveTargetIntent(preparationIntent) }
            guard let thread = library.thread(id: threadID) else { throw NativeChatLibraryServiceError.threadNotFound }
            if frozenPending != nil {
                guard owner.paneID == paneID, owner.threadID == threadID,
                      owner.selectionGeneration == selectionGeneration,
                      frozenPending?.userMessage.content == prompt else {
                    throw MemoryPreparationFailure.changed
                }
            }
            let skills = try sentSkills(picks, continuingCreator: retrySource == nil)
            try Self.requireRoom(for: skills + alwaysSkills(thread.project, configuration: configuration, picked: skills),
                                 listed: listedSkills(thread.project, configuration: configuration, picked: skills),
                                 prompt: prompt, configuration: configuration)
            if !linkedPhoneIsProjectless, let fileAssistance {
                lease = try fileAssistance.begin(scope: assistanceScope, requestID: requestID)
            }
            workspaceRun = !linkedPhoneIsProjectless && lease == nil && configuration.admitsWorkspaceBinding
                ? try workspaceBinding?() : nil
            let memoryRun = configuration.provider.kind.isSubscription || !configuration.admitsModelTools ? nil : try memoryBindingForSend(
                workspace: workspaceRun, browser: browserTarget, fileAssistance: lease)
            // A proven unsent retry keeps its earlier failed attempt on disk,
            // but sends that prompt only once in this provider request.
            let excludedPromptID = retrySource?.excludedTailPromptID
            let dispatch = NativeChatContextAccounting.Dispatch(
                requestID: requestID, providerID: configuration.provider.providerId,
                modelID: configuration.provider.modelId)
            let planned = try folderCapture.map {
                try planFolderContext($0, thread: thread, prompt: prompt,
                    configuration: configuration, dispatch: dispatch, excludingPromptMessageID: excludedPromptID)
            } ?? planContext(thread: thread, prompt: prompt,
                            configuration: configuration, dispatch: dispatch, excludingPromptMessageID: excludedPromptID)
            let runtimeContextPolicy = try planned.accounting.capacityPolicy.map {
                try NativeRuntimeContextPolicy(resolution: $0)
            }
            let plannedHistory = try planned.history()
            let history = plannedHistory
            // Removal only shrinks the already budgeted plan. Final authenticated
            // frame preflight and runtime accounting still run on this request.
            request = try NativeRuntimeGenerateRequest(requestID: requestID, prompt: prompt,
                history: history,
                provider: configuration.provider, timeout: timeout,
                maximumOutputTokens: planned.maximumOutputTokens,
                maximumTurnOutputTokens: lease == nil ? nil : configuration.effectiveMaximumTurnOutputTokens,
                contextPolicy: runtimeContextPolicy,
                criticalStateExpectation: planned.criticalStateExpectation,
                expandedFrameAuthorization: try Self.expandedFrameAuthorization(
                    for: planned.accounting.capacityPolicy,
                    provider: configuration.provider,
                    apiKey: configuration.apiKey),
                fileAssistance: lease?.context,
                attachments: try runtimeComposerAttachments(configuration, from: capturedAttachments),
                attachmentPublication: try attachmentPublication(for: capturedAttachments), apiKey: configuration.apiKey,
                workspace: configuration.provider.kind.isSubscription ? nil : workspaceRun?.configuration,
                memory: memoryRun?.configuration,
                subscriptionConnectionID: configuration.subscriptionConnectionID,
                subscriptionPurpose: planned.subscriptionPurpose,
                reasoningEffort: configuration.reasoningEffort,
                browserBinding: bindBrowserTarget(lease == nil ? browserTarget : nil,
                    configuration: configuration, workspace: workspaceRun),
                memoryBinding: memoryRun, extensionBinding: lease == nil
                    ? try extensionBinding(for: thread.project, requestID: requestID, configuration: configuration, owner: owner,
                                           prompt: prompt, skills: skills) : nil,
                subscriptionSkills: configuration.provider.kind.isSubscription ? skills : [])
            try Self.preflightDurableHistory(request)
            accounting = configuration.provider.kind.isSubscription
                ? planned.accounting.recordingSubscriptionPreparation(
                    admissions: preparationIntent?.summaryAdmissions ?? 0, purpose: planned.subscriptionPurpose)
                : planned.accounting
            pendingBegin = try frozenPending ?? library.makePendingBeginExecution(
                prompt: prompt,
                userMessageID: UUID(),
                assistantMessageID: UUID(),
                provider: request.provider,
                owner: owner,
                composerAttachmentsIncluded: !request.attachments.isEmpty,
                syncAttachments: request.attachments.isEmpty ? nil : request.attachments.map {
                    // Sync publishes safe leaf labels. The provider request still carries the selected relative path.
                    NativeChatSyncAttachment(fileName: String($0.name.split(separator: "/").last ?? ""),
                                             size: Int64($0.bytes.count))
                },
                localAttachments: !library.usesFolderStorage || request.attachments.isEmpty ? nil :
                    try NativeSentAttachmentSnapshot.from(request.attachments),
                retrySourceMessageID: retrySource?.isProvenEmpty == true ? retrySource?.prompt.id : nil,
                // An attachment Retry uses an ordinary saved message. Older
                // readers only allow attempt links between text-only messages.
                previousAttemptMessageID: retrySource?.isProvenEmpty == false && capturedAttachments.isEmpty
                    ? retrySource?.prompt.id : nil,
                archivedRetryPrompt: retrySource?.archived == true ? retrySource?.prompt : nil,
                linkedPhoneOrigin: linkedPhoneInput?.origin
            )
        } catch {
            fileAssistance?.finish(lease: lease, restoreContext: true)
            errorMessage = Self.message(error); state = .failed
            return false
        }
        let invocation: RuntimeInvocation
        do { invocation = try reserveInvocation(request, binding: workspaceRun, owner: owner, library: library) }
        catch {
            fileAssistance?.finish(lease: lease, restoreContext: true)
            errorMessage = Self.message(error); state = .failed
            return false
        }

        let isLinkedPhoneInput = linkedPhoneInput != nil
        let composerSubmission = ComposerSubmission(ownerID: library.ownerID, threadID: owner.threadID,
            revision: linkedPhoneInput?.revision ?? draftRevision, rawText: sendInput, userMessageID: pendingBegin.userMessage.id)
        var acknowledgedComposerRevision: UUID?
        errorMessage = nil
        streamingResponse = ""
        runOwner = owner
        preparedRun = invocation.prepared.map { (owner, $0) }
        activeProvider = request.provider
        state = .preparing(requestID: requestID)
        browserCancellation = request.browserBinding.map { (request.requestID, $0) }
        workspaceCancellation = workspaceRun.map { (requestID, $0.cancellationIntent) }
        let userMessageID = pendingBegin.userMessage.id
        let assistantMessageID = pendingBegin.context.assistantMessageID
        if !isLinkedPhoneInput {
            unsentPrompt = (owner: owner, prompt: composerSubmission.rawText, revision: composerSubmission.revision,
                            userMessageID: userMessageID, stopped: false)
        }
        do {
            let started = try library.startOwnedRun(owner) { [weak self, weak library] in
                guard let self, let library else { return }
                defer {
                    // Whatever is still provisional here never reached the
                    // runtime, so it must not survive this run.
                    discardProvisionalAccounting(for: owner)
                    fileAssistance?.finish(lease: lease, restoreContext: false)
                    finishPreparedPresentation(owner: owner, library: library, prepared: invocation.prepared)
                }
                do {
                    if !isLinkedPhoneInput { try await prepareComposerSubmission(composerSubmission) }
                    try Task.checkCancellation()
                    try requireProjectSendAccess()
                    guard isPreparing(owner, library: library), request.attachmentPublication?.isCurrent != false else {
                        throw NativeRuntimeError.cancelled
                    }
                    let (committedUser, _) = try await library.beginExecution(pendingBegin)
                    if !picks.isEmpty { library.sentSkillPicks[userMessageID] = picks }
                    if ownsComposerPicks, library.skillPicks[owner.threadID] == picks { library.skillPicks[owner.threadID] = nil }
                    try library.configureResponseLimit(owner: owner, maximumResponseBytes:
                        request.usesGenerationIdleTimeout ? NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes :
                            NativeChatLibraryLimits.maximumMessageBytes)
                    // Canonical acknowledgement is independent of current pane
                    // selection and of Quit's user-input freeze. Only this exact
                    // revision is consumed; later typing remains untouched.
                    if !isLinkedPhoneInput, self.library === library, selectedThreadID == composerSubmission.threadID,
                       draftRevision == composerSubmission.revision,
                       draftValue.utf8.elementsEqual(composerSubmission.rawText.utf8) {
                        restoreComposerDraft("", revision: UUID())
                        acknowledgedComposerRevision = draftRevision
                    }
                    if !isLinkedPhoneInput { commitComposerSubmission(composerSubmission) }
                    guard isPreparing(owner, library: library), linkedPhoneRunIsCurrent?() != false else {
                        cancelPrepared(invocation.prepared, owner: owner, library: library)
                        _ = await persistTerminalCancellation(owner: owner, library: library)
                        return
                    }
                    present(committedUser)
                    guard isPreparing(owner, library: library), linkedPhoneRunIsCurrent?() != false,
                          request.attachmentPublication?.isCurrent != false else {
                        cancelPrepared(invocation.prepared, owner: owner, library: library)
                        _ = await persistTerminalCancellation(owner: owner, library: library)
                        return
                    }
                    var acceptedAttachments = false
                    @MainActor func acceptAttachments() {
                        guard !acceptedAttachments else { return }
                        acceptedAttachments = true
                        retryableAttachments = capturedAttachments.isEmpty ? nil : AttachmentRetry(
                            owner: library.ownerID, threadID: threadID, selectionGeneration: selectionGeneration,
                            promptID: userMessageID, attachments: capturedAttachments)
                        if retrySource == nil, !capturedAttachments.isEmpty, composerAttachments == capturedAttachments {
                            composerAttachments = []
                            composerAttachmentsDidChange?()
                        }
                    }
                    state = .running(requestID: requestID)
                    var reportedModelID: String?
                    var reply = NativeReceivedChatReply()
                    var reasoningReply = NativeReceivedChatReply()
                    for try await event in events(for: invocation) {
                        guard isCurrent(owner, library: library) else {
                            cancelPrepared(invocation.prepared, owner: owner, library: library)
                            _ = await persistTerminalCancellation(owner: owner, library: library)
                            return
                        }
                        guard request.memoryBinding?.grantPublication.isCurrent != false,
                          request.attachmentPublication?.isCurrent != false else {
                            streamingResponse = ""
                            throw NativeRuntimeError.cancelled
                        }
                        guard try shouldDeliverBufferedClaudeEvent(request, binding: workspaceRun) else { continue }
                        // Deliberately below the delivery fence and the ownership
                        // guard: this is the first point at which "an event for
                        // this run is being applied to this pane" is true. An
                        // event that fails the fence never reached the user, so
                        // it must not publish, and a superseded run must not
                        // publish onto whatever replaced it.
                        publishProvisionalAccounting(for: owner)
                        switch event {
                        case .waitingForConnection(let connection):
                            waitingConnection = connection
                        case .accepted:
                            acceptAttachments()
                            waitingConnection = nil
                            toolActivity = nil
                            retainContextAccounting(invocation.prepared, owner: owner)
                            break
                        case .contextProgress(let progress):
                            guard state == .running(requestID: requestID), !Task.isCancelled else { break }
                            contextProgress = progress
                        case .requestWitness:
                            retainContextAccounting(invocation.prepared, owner: owner)
                        case .contextSettled:
                            contextProgress = nil
                            retainContextAccounting(invocation.prepared, owner: owner)
                        case .toolActivity(let name, let path), .workspaceToolActivity(let name, let path, _, _):
                            toolActivity = Self.activityLabel(tool: name, path: path)
                        case .answeringModel(let modelID):
                            reportedModelID = modelID
                        case .reasoningDelta(let text):
                            acceptAttachments()
                            await recordSkillUse(request, owner: owner, library: library, continuingCreator: picks.isEmpty)
                            let visible = reasoningReply.append(text, retainingTrailingWhitespace: true)
                            if !visible.isEmpty { try admitReasoning(visible, maximumBytes: request.maximumResponseTextBytes) }
                        case .delta(let text):
                            acceptAttachments()
                            await recordSkillUse(request, owner: owner, library: library, continuingCreator: picks.isEmpty)
                            let visible = reply.append(text, retainingFileText: lease != nil)
                            if !visible.isEmpty { try admitVisibleResponse(visible, owner: owner, library: library) }
                        case .toolReceiptDelivered:
                            refreshFromLibrary()
                        case .completed, .fileProposal:
                            acceptAttachments()
                            await recordSkillUse(request, owner: owner, library: library, continuingCreator: picks.isEmpty)
                            library.freezeResponse(owner: owner)
                            let completion = try prepareCompletion(event, request: request, lease: lease, received: reply, reasoningReply: reasoningReply)
                            let committedAssistant = try await library.completeExecution(
                                text: completion.text, finishReason: completion.finishReason, usage: completion.usage,
                                owner: owner, fileAssistance: completion.marker,
                                memoryCitation: memoryCitation(request, text: completion.text), reasoning: completion.reasoning,
                                localTaskHandoff: completion.handoff, publicationFence: request.attachmentPublication?.result ?? request.memoryBinding?.selectionFence
                                    ?? (request.provider.kind == .claude ? workspaceRun?.publicationFence : nil))
                            guard isCurrent(owner, library: library), state == .running(requestID: requestID), !Task.isCancelled else { return }
                            guard request.attachmentPublication?.isCurrent != false else {
                                streamingResponse = ""
                                throw NativeRuntimeError.cancelled
                            }
                            if let lease {
                                fileAssistance?.publish(lease: lease, scope: assistanceScope, messageID: assistantMessageID)
                            }
                            try validateClaudeDelivery(request, binding: workspaceRun)
                            present(committedAssistant)
                            rememberCreatorReply(assistantMessageID, text: completion.text, revision: creatorRevision)
                            rememberAnsweringModel(reportedModelID, messageID: assistantMessageID, request: request)
                            streamingResponse = ""
                            state = .idle
                            clearPrepared(owner)
                            refreshServerLimitAfterReply(request, prepared: invocation.prepared)
                            runOwner = nil
                            task = nil
                            return
                        }
                    }
                    try validateClaudeDelivery(request, binding: workspaceRun)
                    throw NativeRuntimeError.runtimeFailure(
                        code: "ended-without-response",
                        message: "The local model runtime ended without a response."
                    )
                } catch {
                    library.freezeResponse(owner: owner)
                    if await completeClaudeAgentFallback(error, request: request, workspace: workspaceRun,
                                                         owner: owner, library: library) { return }
                    let cancelled = wasCancelled(error, request: request)
                    let failure = await persistProviderFailure(error, configuration: configuration,
                        owner: owner, library: library, prepared: invocation.prepared, cancelled: cancelled, hadTransientFileContext: request.fileAssistance != nil)
                    guard failure.persisted else { return }
                    guard isCurrent(owner, library: library) else { return }
                    streamingResponse = ""
                    if cancelled {
                        completeCancellation(requestID)
                    } else {
                        fileAssistance?.finish(lease: lease, restoreContext: true)
                        if !isLinkedPhoneInput, lease != nil || error is NativeChatProjectSendError,
                           !presentationIsDetached, draftValue.isEmpty, draftRevision == acknowledgedComposerRevision,
                           selectedThreadID == owner.threadID {
                            draft = composerSubmission.rawText
                            if ownsComposerPicks { skillPicks = picks }
                            if error is NativeChatProjectSendError {
                                recoveredProjectPrompt = (owner.threadID, userMessageID, draftRevision)
                            }
                        }
                        // Accounting is cleared by the `.failed` transition below,
                        // which is the single mechanism for it. A second clear here
                        // only invited the two from diverging.
                        state = .failed
                        let formattedError = failure.contextRejectionMessage ?? Self.failureMessage(error, request: request, engineEstimatedInputTokens: self.engineEstimatedInputTokens)
                        errorMessage = formattedError
                        errorIsContextLimit = NativeContextLimitErrorPresentation.isContextLimitError(error)
                        if errorIsContextLimit { contextLimitErrorByExecutionID[request.requestID] = formattedError }
                        clearPrepared(owner)
                        runOwner = nil
                        task = nil
                    }
                }
            }
            if presentationIsDetached { library.retainBackgroundRun(self, owner: owner) }
            creatorContinuation = nil
            task = started
            // NOT published here. Owning a run proves this method dispatched it,
            // not that the runtime accepted it: a send cancelled or failed while
            // the runtime still holds its events would otherwise leave accounting
            // on screen for a request the model never saw. It is promoted on the
            // first real runtime event for this same owner.
            provisionalAccounting = accounting.map { (owner, $0) }
        } catch {
            cancelPrepared(invocation.prepared, owner: owner, library: library)
            library.releaseRun(owner)
            clearPrepared(owner)
            fileAssistance?.finish(lease: lease, restoreContext: true)
            unsentPrompt = nil
            // The raw composer was never cleared before canonical admission.
            runOwner = nil
            state = .failed
            errorMessage = Self.message(error)
            return false
        }
        return true
    }

    struct ComposerSubmission: Sendable {
        let ownerID: LocalProfileID
        let threadID: UUID
        let revision: UUID
        let rawText: String
        let userMessageID: UUID
    }

    func cancelWorkspaceRun() {
        if let rejoinedRun { rejoinedRun.cancelWorkspaceRun(); return }
        guard let captured = workspaceCancellation else { return }
        switch state {
        case .preparing(let id), .running(let id):
            guard id == captured.requestID else { return }
            cancel(userInitiated: false)
        default: return
        }
    }

    @discardableResult
    func cancelWorkspaceRun(publicationFence: NativeWorkspacePublicationFence) -> Bool {
        if let rejoinedRun { return rejoinedRun.cancelWorkspaceRun(publicationFence: publicationFence) }
        guard activeWorkspacePublication === publicationFence,
              let captured = workspaceCancellation else { return false }
        switch state {
        case .preparing(let id), .running(let id):
            guard id == captured.requestID else { return false }
            cancel(userInitiated: false)
            return true
        default: return false
        }
    }

    /// User Close keeps the Side Chat's already-visible partial in memory before
    /// cancellation clears streaming presentation. This is not a completion receipt.
    func cancelSideChatRetainingPartialResponse() {
        guard sideChatSeed != nil else { return }
        if case .running = state {
            let visibleAnswer = displayedStreamingResponse
            if !visibleAnswer.isEmpty {
                append(NativeChatPaneMessage(role: .assistant, content: visibleAnswer))
            }
        }
        cancel()
    }

    func cancel(userInitiated: Bool = true) {
        creatorContinuation = nil
        if let rejoinedRun { rejoinedRun.cancel(userInitiated: userInitiated); return }
        if isRunning || isPreparingChatSend { linkedPhoneStopRequested?() }
        if let stopConnectionWait { stopConnectionWait(); return }
        if memoryPreparation != nil { fileAssistance?.invalidate(); cancelMemoryPreparation(); return }
        if archiveSendPreparation != nil { fileAssistance?.invalidate(); cancelArchiveSendPreparation(); return }
        let requestID: String
        switch state {
        case .preparing(let id), .running(let id): requestID = id
        case .branching:
            _ = invalidateRun()
            let cancellation = invalidateBranchOperation()
            invalidateBranchConfirmations()
            errorMessage = nil
            streamingResponse = ""
            if state != .closed { state = .idle }
            if let cancellation { Task { await cancellation.value } }
            return
        default: return
        }
        if let owner = runOwner {
            if userInitiated { library?.recordUserStop(owner: owner) }
            library?.freezeResponse(owner: owner)
        }
        if workspaceCancellation?.requestID == requestID { workspaceCancellation?.intent.cancel() }
        fileAssistance?.invalidate()
        state = .cancelling(requestID: requestID)
        let owner = runOwner, running = task, branching = branchTask
        if let standaloneRun, standaloneRun.requestID == requestID {
            if userInitiated { userStoppedStandaloneRequestID = requestID }
            standaloneRun.requestCancellation()
            retainStandaloneAccounting(standaloneRun)
            running?.cancel()
            branching?.cancel()
            completeCancellation(requestID)
            // The standalone owner retains both the exact prepared handle and
            // an independent producer join. Stop only changes presentation;
            // physical cleanup continues to gate the next admitted run.
            return
        }
        presentStreamingResponseImmediately(streamingResponse)
        if let owner, let prepared = preparedHandle(owner) {
            cancelPrepared(prepared, owner: owner, library: library)
            running?.cancel()
            branching?.cancel()
            if pendingClaudeAgentFallback == owner { completeCancellation(requestID) }
            // The producer persists its terminal result. Its independent library
            // watcher owns joins; Stop must not wait on physical cleanup here.
            return
        }
        running?.cancel()
        branching?.cancel()
        let cancellationID = UUID()
        pendingStopID = cancellationID
        let cancellation = Task { [runtime, weak library, weak self] in
            await runtime.cancel(requestID: requestID)
            await branching?.value
            await running?.value
            if let owner { library?.releaseRun(owner) }
            guard let self else { return }
            if pendingStopID == cancellationID { pendingStopID = nil }
            invalidationTasks.removeValue(forKey: cancellationID)
            guard state == .cancelling(requestID: requestID), runOwner == owner else { return }
            if let owner, let library, library.isCurrent(owner) {
                presentTerminalPersistenceFailure(owner: owner, library: library)
                return
            }
            completeCancellation(requestID, afterDrain: true)
            branchOperationOwner = nil
            branchTask = nil
        }
        invalidationTasks[cancellationID] = PendingInvalidation(
            threadID: owner?.threadID ?? selectedThreadID,
            task: cancellation
        )
    }

    func dismissError() {
        errorMessage = nil
        errorIsContextLimit = false
        if state == .failed { state = .idle }
    }

    private struct AttachmentRetry: Equatable {
        let owner: LocalProfileID
        let threadID: UUID
        let selectionGeneration: UInt64
        let promptID: UUID
        let attachments: [NativeComposerAttachment]
    }

    private func attachmentRetry(for prompt: NativeChatMessageRecord, threadID: UUID) -> AttachmentRetry? {
        guard prompt.composerAttachmentsIncluded, let retryableAttachments,
              retryableAttachments.owner == library?.ownerID,
              retryableAttachments.threadID == threadID,
              retryableAttachments.selectionGeneration == selectionGeneration,
              retryableAttachments.promptID == prompt.id,
              (try? validateComposerMemoryGrants(in: retryableAttachments.attachments)) != nil else { return nil }
        return retryableAttachments
    }

    private struct SameChatRetry {
        let thread: NativeChatThreadRecord
        let prompt: NativeChatMessageRecord
        let archived: Bool
        var recoveredDraftRevision: UUID? = nil
        var attachmentRetry: AttachmentRetry? = nil
        /// Skills of the original message. Nil sends the ones in the composer.
        var skills: [NativeSkillPick]? = nil

        var isProvenEmpty: Bool { NativeChatRetrySafety.unsentPrompt(in: thread)?.id == prompt.id }
        var excludedTailPromptID: UUID? {
            guard thread.messages.last?.id == prompt.id,
                  let execution = thread.executions.first(where: { $0.userMessageID == prompt.id }),
                  thread.toolHistory?.records.contains(where: { $0.executionID == execution.executionID && !$0.isSkillUse }) != true
            else { return nil }
            return prompt.id
        }
    }

    private func recoveredProjectRetry(in library: NativeChatLibraryService) -> SameChatRetry? {
        guard let recovered = recoveredProjectPrompt, recovered.threadID == selectedThreadID,
              recovered.revision == draftRevision, composerAttachments.isEmpty,
              fileAssistance?.contextPresentation == nil,
              let thread = library.thread(id: recovered.threadID),
              thread.messages.last?.id == recovered.promptID,
              let prompt = thread.retryPrompt(id: recovered.promptID),
              prompt.content.utf8.elementsEqual(composerPrompt.utf8) else { return nil }
        return .init(thread: thread, prompt: prompt, archived: false, recoveredDraftRevision: recovered.revision)
    }

    /// All Retry controls use ordinary send admission in the selected chat.
    func requestRetry() {
        modelUsage?.refreshCalendar()
        guard canRetryLastResponse, branchInputAdmission(.request) else { return }
        if sideChatSeed != nil { retrySideChat(); return }
        if canQueueRetryAfterCleanup { queueRetryAfterCleanup?(nil); return }
        guard let library, let threadID = selectedThreadID, let source = library.thread(id: threadID),
              let prompt = lastRetryPrompt(in: source) else { return }
        requestSameChatRetry(source: source, prompt: prompt)
    }

    private func requestSameChatRetry(source: NativeChatThreadRecord, prompt: NativeChatMessageRecord, archived: Bool = false,
                                      skills: [NativeSkillPick]? = nil) {
        guard branchInputAdmission(.request), let library, library.canStartRun(threadID: source.id) else { return }
        let captured = archived ? nil : attachmentRetry(for: prompt, threadID: source.id)
        guard !prompt.composerAttachmentsIncluded || captured != nil,
              source.executions.first(where: { $0.userMessageID == prompt.id })?.failureCode != .providerFailedWithoutReplayableContext else {
            errorMessage = "To retry, attach the original files or notes again and send the original question here. Nothing was sent."
            return
        }
        guard draft.isEmpty, composerAttachments.isEmpty, fileAssistance?.contextPresentation == nil else {
            errorMessage = "Your draft and attached context are kept. Clear them before retrying this request."
            return
        }
        do {
            let picks = skills ?? originalPicks(of: prompt, in: source, library: library)
            let kept = picks.filter { extensions?.pickable($0) != nil }
            guard kept == picks else {
                missingSkillRetry = .init(names: picks.filter { !kept.contains($0) }.map(\.name), kept: kept,
                                          promptID: prompt.id, archivedPrompt: archived ? prompt : nil)
                return
            }
            let retry = SameChatRetry(thread: source, prompt: prompt, archived: archived,
                                      attachmentRetry: captured, skills: picks)
            try validateSameChatRetrySource(retry, library: library)
            let selected = try configuration?() ?? NativeModelConfiguration(provider: provider)
            if retry.isProvenEmpty && selected.provider.kind.isSubscription {
                errorMessage = "Choose a local model in this chat, then Retry. Nothing was sent."
                return
            }
            guard applyModelToolCapability(selected, hasFileAssistance: false) else { return }
            subscriptionDispatchGroup = nil
            subscriptionDispatchOwners.removeAll()
            retainedContextAccounting = nil
            contextProgress = nil
            beginSubscriptionDispatchGroup(provider: selected.provider.kind)
            _ = sendDurably(timeout: nil, configuration: selected, retrySource: retry)
        } catch {
            state = .failed
            errorMessage = Self.message(error)
        }
    }

    private func validateSameChatRetrySource(_ source: SameChatRetry,
                                            library: NativeChatLibraryService) throws {
        try Task.checkCancellation()
        let draftMatches = source.recoveredDraftRevision.map {
            $0 == draftRevision && source.prompt.content.utf8.elementsEqual(composerPrompt.utf8)
        } ?? draft.isEmpty
        guard self.library === library, selectedThreadID == source.thread.id,
              draftMatches, composerAttachments.isEmpty, fileAssistance?.contextPresentation == nil,
              library.thread(id: source.thread.id) == source.thread,
              !source.prompt.composerAttachmentsIncluded ||
                  (source.attachmentRetry != nil && source.attachmentRetry == attachmentRetry(for: source.prompt, threadID: source.thread.id)),
              source.thread.retryPrompt(id: source.prompt.id,
                  allowingComposerAttachments: source.attachmentRetry != nil) == source.prompt ||
                  (source.archived && !source.thread.messages.contains(where: { $0.id == source.prompt.id })),
              !source.thread.messages.contains(where: { $0.retryPredecessorID == source.prompt.id }) else {
            throw MemoryPreparationFailure.changed
        }
    }

    private func branchNeedsReview(_ confirmation: NativeChatPaneBranchConfirmation) -> Bool {
        library?.branchConfirmationRequiresReview(id: confirmation.id) ?? true
    }

    /// The edit sheet explains retained effects before its explicit Send action.
    /// Raw confirmations cannot bypass that review for a tool-bearing source.
    @discardableResult
    func confirmReviewedEdit(_ confirmation: NativeChatPaneBranchConfirmation, editedPrompt: String) -> Bool {
        guard confirmation.kind == .edit else { return false }
        return confirmBranchAfterReview(confirmation, editedPrompt: editedPrompt, reviewedEdit: confirmation)
    }

#if !FUSION_RELEASE_BUILD
    func makeRetryConfirmation() -> NativeChatPaneBranchConfirmation? {
        guard !modelUsageLimitReached, canBeginBranch,
              let library, let threadID = selectedThreadID, library.canRetry(threadID: threadID),
              let confirmation = library.makeRetryConfirmation(threadID: threadID) else { return nil }
        let paneConfirmation = NativeChatPaneBranchConfirmation(
            confirmation: confirmation,
            paneID: paneID,
            sourceThreadID: threadID,
            selectionGeneration: selectionGeneration
        )
        branchConfirmations[paneConfirmation.id] = paneConfirmation
        return paneConfirmation
    }
#endif

    func makeEditConfirmation(messageID: UUID) -> NativeChatPaneBranchConfirmation? {
        guard canEditAndBranch(messageID: messageID), let library, let threadID = selectedThreadID,
              let confirmation = library.makeEditConfirmation(threadID: threadID, messageID: messageID) else {
            return nil
        }
        let paneConfirmation = NativeChatPaneBranchConfirmation(
            confirmation: confirmation,
            paneID: paneID,
            sourceThreadID: threadID,
            selectionGeneration: selectionGeneration
        )
        branchConfirmations[paneConfirmation.id] = paneConfirmation
        return paneConfirmation
    }

    func cancelPendingArchiveBranchCapture() {
        archiveBranchCapture = nil
    }

    func requestArchivedEditConfirmation(messageID: UUID) -> Task<NativeChatPaneBranchConfirmation?, Never>? {
        guard archiveBranchCapture == nil, canBeginBranch, branchInputAdmission(.request),
              let library, let threadID = selectedThreadID,
              library.hasEarlierArchivedHistory(threadID: threadID),
              canEditAndBranch(messageID: messageID) else { return nil }
        let token = UUID(), generation = selectionGeneration
        archiveBranchCapture = (token, threadID)
        return Task { [weak self, weak library] in
            guard let self, let library else { return nil }
            defer {
                if self.archiveBranchCapture?.id == token { self.archiveBranchCapture = nil }
            }
            do {
                let confirmation = try await library.captureArchiveBranchConfirmation(
                    threadID: threadID, messageID: messageID, kind: .edit)
                guard self.archiveBranchCapture?.id == token,
                      self.library === library, self.selectedThreadID == threadID,
                      self.selectionGeneration == generation, self.canBeginBranch,
                      self.branchInputAdmission(.request),
                      self.canEditAndBranch(messageID: messageID) else {
                    library.cancelBranchConfirmation(id: confirmation.id)
                    return nil
                }
                self.archiveBranchCapture = nil
                let paneConfirmation = NativeChatPaneBranchConfirmation(
                    confirmation: confirmation, paneID: self.paneID,
                    sourceThreadID: threadID, selectionGeneration: generation)
                self.branchConfirmations[paneConfirmation.id] = paneConfirmation
                return paneConfirmation
            } catch {
                if self.archiveBranchCapture?.id == token,
                   self.library === library, self.selectedThreadID == threadID,
                   self.selectionGeneration == generation {
                    self.archiveBranchCapture = nil
                    self.errorMessage = Self.message(error)
                }
                return nil
            }
        }
    }

    func cancelBranchConfirmation(_ confirmation: NativeChatPaneBranchConfirmation) {
        guard branchConfirmations.removeValue(forKey: confirmation.id) == confirmation else { return }
        library?.cancelBranchConfirmation(id: confirmation.id)
    }

    /// Consumes an exact pane-bound confirmation and installs the immutable
    /// branch-operation owner synchronously before storage can suspend.
    @discardableResult
    func confirmBranch(
        _ confirmation: NativeChatPaneBranchConfirmation,
        editedPrompt: String? = nil,
        timeout: Duration? = nil
    ) -> Bool {
        confirmBranchAfterReview(confirmation, editedPrompt: editedPrompt, timeout: timeout)
    }

    private func confirmBranchAfterReview(
        _ confirmation: NativeChatPaneBranchConfirmation,
        editedPrompt: String? = nil,
        timeout: Duration? = nil,
        reviewedEdit: NativeChatPaneBranchConfirmation? = nil
    ) -> Bool {
        guard !branchNeedsReview(confirmation) ||
                (confirmation.kind == .edit && reviewedEdit == confirmation),
              !confirmation.confirmation.historicalRetry || editedPrompt == nil,
              branchInputAdmission(.confirmation(confirmation.id)),
              canBeginBranch,
              confirmation.paneID == paneID,
              confirmation.sourceThreadID == selectedThreadID,
              confirmation.selectionGeneration == selectionGeneration,
              branchConfirmations.removeValue(forKey: confirmation.id) == confirmation,
              let library else { return false }

        let configuration: NativeModelConfiguration
        let initializeSelection: (@MainActor (UUID) throws -> Void)?
        do {
            configuration = try self.configuration?() ?? NativeModelConfiguration(provider: provider)
            initializeSelection = try prepareBranchSelection?()
            // Validate the captured routing/credential value and prepared-run
            // capability before a branch can be durably inserted. The eventual
            // branch request plans against this same captured configuration;
            // this validation request is never dispatched.
            let contextResolution = configuration.provider.kind.isSubscription ? nil :
                try NativeChatContextBudgetPolicy.resolve(
                    configuration.chatPlanningContextCapacity, purpose: .conversation,
                    providerMaximumOutputTokens: configuration.providerMaximumOutputTokens,
                    localGenerationOutputAllowanceTokens: configuration.maximumTurnOutputTokens,
                    requestedOutputOverrideTokens: configuration.requestedOutputOverrideTokens)
            let contextPolicy = try contextResolution.map(NativeRuntimeContextPolicy.init(resolution:))
            let validation = try NativeRuntimeGenerateRequest(prompt: "Validate model configuration",
                provider: configuration.provider, timeout: timeout,
                maximumOutputTokens: contextResolution?.maximumOutputTokens ?? 2048,
                contextPolicy: contextPolicy,
                expandedFrameAuthorization: try Self.expandedFrameAuthorization(
                    for: contextResolution,
                    provider: configuration.provider,
                    apiKey: configuration.apiKey),
                apiKey: configuration.apiKey,
                subscriptionConnectionID: configuration.subscriptionConnectionID,
                reasoningEffort: configuration.reasoningEffort)
            try NativeRuntimeWireCodec.preflight(validation)
            guard contextPolicy == nil || runtime.supportsPreparedRuns(for: validation) else {
                throw NativeRuntimeError.unsupportedContextPolicy
            }
        }
        catch {
            library.cancelBranchConfirmation(id: confirmation.id)
            if error as? NativeRuntimeError == .unsupportedContextPolicy ||
                error as? NativeModelConnectionError == .modelNoLongerListed {
                errorMessage = Self.message(error)
            } else {
                errorMessage = "The model connection is unavailable. Check Models in Settings."
            }
            state = .failed
            return false
        }
        _ = applyModelToolCapability(configuration, hasFileAssistance: false)
        let adoptProjectAccess = prepareBranchProjectAccess?()
        activeProvider = configuration.provider
        fileAssistance?.invalidate()
        let owner = NativeChatBranchOperationOwner(
            operationID: UUID(), paneID: paneID,
            sourceThreadID: confirmation.sourceThreadID,
            selectionGeneration: confirmation.selectionGeneration,
            confirmationID: confirmation.id
        )
        branchOperationOwner = owner
        state = .branching(operationID: owner.operationID)
        errorMessage = nil
        streamingResponse = ""
        do {
            branchTask = try library.startBranchOperation(owner: owner) { [weak self, weak library] in
                guard let self, let library else { return }
                do {
                    let selectModel: @MainActor (UUID) throws -> Void = { id in
                        guard self.isCurrentBranchOperation(owner, library: library) else { throw NativeModelConnectionError.busy }
                        try initializeSelection?(id)
                    }
                    let branch: NativeChatThreadRecord
                    let promptID: UUID
                    let prompt: String
                    if confirmation.confirmation.historicalRetry {
                        branch = try await library.commitHistoricalRetry(confirmation.confirmation, owner: owner,
                            initializeSelection: selectModel)
                        promptID = confirmation.targetMessageID
                        prompt = confirmation.targetMessageContent
                    } else {
                        let result = try await library.commitBranch(confirmation.confirmation,
                            editedPrompt: editedPrompt, initializeSelection: selectModel)
                        branch = result.thread
                        promptID = result.intent.submittedMessageID
                        prompt = result.intent.submittedContent
                    }
                    guard isCurrentBranchOperation(owner, library: library) else { return }
                    await startCommittedBranchRun(branch, promptMessageID: promptID, prompt: prompt,
                        owner: owner, library: library, timeout: timeout, configuration: configuration,
                        adoptProjectAccess: adoptProjectAccess)
                } catch {
                    guard isCurrentBranchOperation(owner, library: library) else { return }
                    branchOperationOwner = nil
                    branchTask = nil
                    state = .failed
                    errorMessage = Self.message(error)
                }
            }
            return true
        } catch {
            library.cancelBranchConfirmation(id: confirmation.id)
            branchOperationOwner = nil
            branchTask = nil
            state = .failed
            errorMessage = Self.message(error)
            return false
        }
    }

    func bind(library: NativeChatLibraryService) {
        guard state != .closed else { return }
        if self.library !== library {
            folderHydrationTask?.cancel()
            folderHydrationTask = nil
            folderHydrationID = nil
            folderHydratedThreadID = nil
            let standaloneToAdopt = standaloneRun
            let runCancellation = invalidateRun()
            let branchCancellation = invalidateBranchOperation()
            invalidateBranchConfirmations()
            self.library?.detach(self)
            self.library = library
            if archivePagerFollowsLibrary { archivePager = library }
            resetArchivePaging()
            library.attach(self)
            if let standaloneToAdopt { library.adoptStandaloneRuntimeRun(standaloneToAdopt) }
            // Binding retires the previous presentation even when both the old
            // and new libraries have no selection. `select(nil)` is otherwise a
            // no-op and cannot be responsible for leaving a cancelled run idle.
            errorMessage = nil
            streamingResponse = ""
            if state != .closed { state = .idle }
            if let runCancellation { Task { await runCancellation.value } }
            if let branchCancellation { Task { await branchCancellation.value } }
        }
        applyInitialSelection()
        refreshFromLibrary()
        startFolderHydration()
    }

    private func applyInitialSelection() {
        guard let library, library.state == .ready, let initialSelection else { return }
        self.initialSelection = nil
        switch initialSelection {
        case .freshDefault:
            select(threadID: library.recentThreads.first?.id)
        case .restored(let id):
            select(threadID: id.flatMap { library.thread(id: $0)?.id })
            if let id, library.thread(id: id) == nil {
                unavailableComposerThreadID = id
                selectionDidChange?()
            }
        }
    }

    func select(threadID: UUID?, inheritingBranchAccess: Bool = false) {
        guard state != .closed else { return }
        let wasUnavailable = unavailableComposerThreadID != nil
        if threadID == nil { unavailableComposerThreadID = nil }
        guard threadID != selectedThreadID else {
            if wasUnavailable, threadID == nil { selectionDidChange?() }
            if folderHydrationTask == nil && !folderThreadIsHydrated { startFolderHydration() }
            return
        }
        let cancellation = invalidateRun()
        let branchCancellation = invalidateBranchOperation()
        invalidateBranchConfirmations()
        publishThreadSelection(threadID, inheritingBranchAccess: inheritingBranchAccess)
        if let thread = threadID.flatMap({ library?.thread(id: $0) }) {
            present(thread)
        } else {
            clearTranscript()
        }
        errorMessage = nil
        streamingResponse = ""
        if state != .closed { state = .idle }
        if let cancellation { Task { await cancellation.value } }
        if let branchCancellation { Task { await branchCancellation.value } }
        startFolderHydration()
    }

    private func publishThreadSelection(_ threadID: UUID?, inheritingBranchAccess: Bool) {
        isPublishingBranchSelection = inheritingBranchAccess
        defer { isPublishingBranchSelection = false }
        selectedThreadID = threadID
    }

    private func startFolderHydration() {
        guard let library, library.usesFolderStorage, let threadID = selectedThreadID,
              folderHydratedThreadID != threadID, folderHydrationTask == nil else { return }
        let generation = selectionGeneration
        let hydrationID = UUID()
        folderHydrationID = hydrationID
        errorMessage = nil
        folderHydrationTask = Task { [weak self, library] in
            do {
                try await library.hydrateFolderThread(threadID)
                guard library.thread(id: threadID) != nil else {
                    throw NativeChatLibraryServiceError.threadNotFound
                }
                guard let self, self.library === library,
                      self.selectedThreadID == threadID,
                      self.selectionGeneration == generation,
                      self.folderHydrationID == hydrationID else { return }
                self.folderHydratedThreadID = threadID
                self.folderHydrationTask = nil
                self.refreshFromLibrary()
            } catch is CancellationError {
                if self?.folderHydrationID == hydrationID { self?.folderHydrationTask = nil }
            } catch {
                guard let self, self.library === library,
                      self.selectedThreadID == threadID,
                      self.selectionGeneration == generation,
                      self.folderHydrationID == hydrationID else { return }
                self.folderHydrationTask = nil
                self.errorMessage = Self.message(error)
            }
        }
    }

    func refreshFromLibrary() {
        guard let threadID = selectedThreadID else { clearTranscript(); return }
        guard let thread = library?.thread(id: threadID) else {
            unavailableComposerThreadID = threadID
            selectedThreadID = nil
            clearTranscript()
            streamingResponse = ""
            return
        }
        if !archiveTailIsResolved && !isLoadingEarlierArchiveHistory {
            hasEarlierArchiveHistory = archivePager?.hasEarlierArchivedHistory(threadID: threadID) == true
        }
        present(thread)
    }

    /// A new source invalidates opaque cursors. Folder append keeps verified
    /// rows as presentation while the next page request starts from its new head.
    func archiveHistorySourceDidChange() {
        if library?.usesFolderStorage == true {
            // Folder history is append only; verified rows stay visible while
            // the next page request resolves a cursor from the current source.
            cancelArchivePaging()
            archiveCursor = nil
            archiveTailIsResolved = false
            archiveHistoryErrorMessage = nil
            archiveHistoryRetryAvailable = true
        } else {
            resetArchivePaging()
        }
        refreshFromLibrary()
    }

    /// A failed read revokes cursors, but already verified rows remain useful
    /// presentation and never become inference or mutation authority.
    func archiveHistorySourceDidFail() {
        cancelArchivePaging()
        archiveCursor = nil
        archiveTailIsResolved = false
        if hasEarlierArchiveHistory || !archivedTranscriptItems.isEmpty {
            archiveHistoryErrorMessage = "Archived history is unavailable in this session. Reopen Fusion to verify and reload it."
            archiveHistoryRetryAvailable = false
        }
        hasEarlierArchiveHistory = false
    }

    /// Loads one earlier immutable archive chunk. The first service request
    /// resolves the active tail's opaque cursor; when that tail is already on
    /// screen, the same user action continues to the first archived chunk.
    func loadEarlierArchiveHistory() {
        guard canLoadEarlierArchiveHistory,
              let threadID = selectedThreadID,
              let pager = archivePager else { return }
        let requestID = UUID()
        let owner = ArchivePagingOwner(
            requestID: requestID,
            pager: ObjectIdentifier(pager),
            threadID: threadID,
            selectionGeneration: selectionGeneration
        )
        archivePagingRequestID = requestID
        isLoadingEarlierArchiveHistory = true
        archiveHistoryErrorMessage = nil
        archiveHistoryRetryAvailable = true
        let startsBefore = archiveTailIsResolved ? archiveCursor : nil
        let resolvesTail = !archiveTailIsResolved
        archivePagingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let first = try await pager.readOnlyArchivePage(
                    threadID: threadID,
                    before: startsBefore
                )
                guard isCurrentArchivePaging(owner, pager: pager) else { return }
                let insertedFirstChunk = prependArchiveChunk(first.chunk)
                archiveTailIsResolved = true
                archiveCursor = first.earlier
                hasEarlierArchiveHistory = first.earlier != nil

                // With an active tail, the first nil-cursor page duplicates the
                // already presented tail. Continue once so one click always
                // reveals older content. An empty-tail source returns an archive
                // chunk immediately, so that chunk is the page for this click.
                if resolvesTail, !insertedFirstChunk, let earlier = first.earlier {
                    let page = try await pager.readOnlyArchivePage(
                        threadID: threadID,
                        before: earlier
                    )
                    guard isCurrentArchivePaging(owner, pager: pager) else { return }
                    _ = prependArchiveChunk(page.chunk)
                    archiveCursor = page.earlier
                    hasEarlierArchiveHistory = page.earlier != nil
                }
                finishArchivePaging(owner)
            } catch is CancellationError {
                guard isCurrentArchivePaging(owner, pager: pager) else { return }
                finishArchivePaging(owner)
            } catch {
                guard isCurrentArchivePaging(owner, pager: pager) else { return }
                let failure = Self.archivePagingFailure(error)
                archiveHistoryErrorMessage = failure.message
                archiveHistoryRetryAvailable = failure.canRetry
                finishArchivePaging(owner)
            }
        }
    }

    /// Synchronously invalidates the full owner tuple before the first await.
    func invalidateForDeletion(threadID: UUID) -> Task<Void, Never> {
        if selectedThreadID == threadID || runOwner?.threadID == threadID ||
            branchOperationOwner?.sourceThreadID == threadID {
            _ = invalidateRun()
            _ = invalidateBranchOperation()
            invalidateBranchConfirmations(sourceThreadID: threadID)
            if selectedThreadID == threadID {
                unavailableComposerThreadID = threadID
                selectedThreadID = nil; clearTranscript(); streamingResponse = ""; errorMessage = nil
            }
            state = state == .closed ? .closed : .idle
        }
        let drains = invalidationTasks.values.filter { $0.threadID == threadID }.map(\.task)
        return Task { for drain in drains { await drain.value } }
    }

    func didDelete(threadID: UUID) {
        if selectedThreadID == threadID {
            unavailableComposerThreadID = threadID
            selectedThreadID = nil; clearTranscript(); streamingResponse = ""; errorMessage = nil
            if state != .closed { state = .idle }
        }
    }

    func invalidateForShutdown() -> Task<Void, Never> {
        stopConnectionWait?()
        folderHydrationTask?.cancel()
        _ = invalidateRun()
        _ = invalidateBranchOperation()
        invalidateBranchConfirmations()
        let archivePaging = cancelArchivePaging()
        streamingResponse = ""
        if state != .closed { state = .idle }
        let pending = drain()
        return Task {
            await archivePaging?.value
            await pending.value
        }
    }

    func drain() -> Task<Void, Never> {
        let invalidations = invalidationTasks.values.map(\.task), branching = branchTask, memory = memoryTask
        let archivePreparation = archiveSendPreparation?.task
        let archivePaging = archivePagingTask
        let folderHydration = folderHydrationTask
        let standalone = standaloneRun
        return Task {
            for invalidation in invalidations { await invalidation.value }
            await branching?.value
            await memory?.value
            await archivePreparation?.value
            await archivePaging?.value
            await folderHydration?.value
            // The library's typed drain owns prepared-run settlement. A pane
            // dispatch drain cannot stand in for that proof or join its producer.
            // Memory or a committed branch may have admitted a successor while
            // their outer task was joined. Re-snapshot legacy dispatch here.
            let running = task
            if runOwner.flatMap({ preparedHandle($0) }) == nil, standalone == nil {
                await running?.value
            }
        }
    }

    func preserveComposerPreferences(from source: NativeChatPaneStore) {
        guard paneID == source.paneID, let library, library === source.library else { return }
        memoryEnabledThreads = source.memoryEnabledThreads
        memoryDestinations = source.memoryDestinations
        memoryDestinationScopes = source.memoryDestinationScopes
        memoryWorkspaces = source.memoryWorkspaces
    }

    func ownsRun(_ owner: NativeChatRunOwner) -> Bool {
        runOwner == owner || unsentPrompt?.owner == owner || pendingClaudeAgentFallback == owner ||
            subscriptionDispatchOwners[owner] != nil
    }

    /// Navigation parks the original prompt and its authority before ordinary
    /// run ownership exists. Window close keeps its normal cancellation path.
    func detachSendPreparationPresentation() -> Bool {
        guard isPreparingChatSend, let selectedThreadID, let library,
              library.sendPreparationPresentation(threadID: selectedThreadID) === self else { return false }
        library.retainBackgroundSendPreparation(self, threadID: selectedThreadID)
        presentationIsDetached = true
        withdrawVisibleContextAuthority()
        return true
    }

    /// Presentation can leave; the exact producer and durable output stay owned by the library.
    func detachRunningPresentation(preservingWorkspaceAuthority: Bool = false) -> Bool {
        switch state {
        case .preparing, .running: break
        default: return false
        }
        guard let runOwner, let library, library.isCurrent(runOwner) else { return false }
        library.retainBackgroundRun(self, owner: runOwner)
        presentationIsDetached = true
        inputBlockWillBegin = {}
        if preservingWorkspaceAuthority { withdrawVisibleContextAuthority() }
        else { withdrawPresentationAuthority() }
        return true
    }

    /// Browser interactions need a visible surface. Project tools instead keep
    /// their captured conversation, grant and run fences while Chat is hidden.
    func withdrawVisibleContextAuthority(keepingBrowser: Bool = false) {
        if !keepingBrowser { browserCancellation?.binding.cancel() }
        if !isPreparingChatSend || fileAssistance?.contextPresentation != nil {
            fileAssistance?.invalidate()
        }
    }

    func withdrawPresentationAuthority() {
        withdrawVisibleContextAuthority()
        activeWorkspacePublication?.revoke()
        cancelWorkspaceRun()
    }

    @discardableResult
    func closePresentation() -> Task<Void, Never> {
        if detachRunningPresentation() { return Task {} }
        return retire()
    }

    @discardableResult
    func retire() -> Task<Void, Never> {
        guard state != .closed else { return drain() }
        folderHydrationTask?.cancel()
        stopConnectionWait?()
        _ = invalidateRun()
        releaseSendPreparation(threadID: selectedThreadID)
        _ = invalidateBranchOperation()
        invalidateBranchConfirmations()
        let archivePaging = cancelArchivePaging()
        let owningLibrary = library
        state = .closed
        streamingResponse = ""
        let pending = drain()
        return Task { [self] in
            await archivePaging?.value
            await pending.value
            owningLibrary?.detach(self)
            if library === owningLibrary { library = nil }
        }
    }

    private func isCurrent(_ requestID: String) -> Bool {
        state == .running(requestID: requestID) || state == .cancelling(requestID: requestID)
    }

    private var canBeginBranch: Bool {
        _ = standaloneCleanupRevision
        return state != .closed && !isRunning && standaloneRun?.blockingCleanupState == nil &&
            library?.canMutate == true &&
            selectedThreadID != nil && folderThreadIsHydrated
    }

    private func isCurrentBranchOperation(
        _ owner: NativeChatBranchOperationOwner,
        library: NativeChatLibraryService
    ) -> Bool {
        branchOperationOwner == owner && selectedThreadID == owner.sourceThreadID &&
        selectionGeneration == owner.selectionGeneration &&
        state == .branching(operationID: owner.operationID) && library.isReady
    }

    private func startCommittedBranchRun(
        _ branch: NativeChatThreadRecord,
        promptMessageID: UUID,
        prompt: String,
        owner branchOwner: NativeChatBranchOperationOwner,
        library: NativeChatLibraryService,
        timeout: Duration?,
        configuration: NativeModelConfiguration,
        adoptProjectAccess: (@MainActor (UUID) async -> Void)?
    ) async {
        guard isCurrentBranchOperation(branchOwner, library: library), selectionGeneration < UInt64.max else {
            return
        }
        selectionGeneration += 1
        invalidateBranchConfirmations()
        publishThreadSelection(branch.id, inheritingBranchAccess: adoptProjectAccess != nil)
        beginSubscriptionDispatchGroup(provider: configuration.provider.kind)
        present(branch)
        if let adoptProjectAccess {
            await adoptProjectAccess(branch.id)
            guard !Task.isCancelled, branchOperationOwner == branchOwner,
                  selectedThreadID == branch.id, selectionGeneration == branchOwner.selectionGeneration + 1,
                  state == .branching(operationID: branchOwner.operationID), library.isReady else { return }
        }
        let browserTarget = captureBrowserTarget(configuration, requestText: prompt)

        var branchFolderCapture: NativeChatFolderContextCapture?
        var branchFolderPreparation: ArchiveSendPreparation?
        var branchThread = branch
        var branchMemory: MemoryPreparation?
        do {
            if library.usesFolderStorage {
                try await library.hydrateFolderThread(branch.id)
                guard branchOperationOwner == branchOwner,
                      selectedThreadID == branch.id,
                      state == .branching(operationID: branchOwner.operationID),
                      let hydrated = library.thread(id: branch.id) else {
                    throw MemoryPreparationFailure.changed
                }
                branchThread = hydrated
                folderHydratedThreadID = branch.id
                present(hydrated)
                let attempt = try makeFolderPreparation(library: library, threadID: branch.id,
                    prompt: prompt, configuration: configuration,
                    browserTarget: browserTarget, manual: false)
                branchFolderPreparation = attempt
                attempt.task = branchTask
                observeFolderPreparation(attempt)
                branchFolderCapture = try await prepareFolderContext(attempt,
                    excludingPromptMessageID: promptMessageID, timeout: timeout)
                try validateArchiveSendPreparation(attempt)
                finishArchiveSendPreparation(attempt)
            } else if try !library.usesFolderStorage && needsMemoryPreparation(thread: branchThread, prompt: prompt,
                configuration: configuration, excludingPromptMessageID: promptMessageID) {
                let attempt = try beginMemoryPreparation(library: library, threadID: branch.id,
                    prompt: prompt, configuration: configuration,
                    excludingPromptMessageID: promptMessageID)
                branchMemory = attempt
                attempt.task = branchTask
                guard await prepareMemory(attempt, library: library, timeout: timeout) else {
                    finishMemoryPreparation(attempt)
                    if branchOperationOwner == branchOwner { branchOperationOwner = nil; branchTask = nil }
                    return
                }
                try validateMemoryPreparation(attempt, library: library)
                finishMemoryPreparation(attempt)
            }
        } catch {
            if let attempt = branchFolderPreparation {
                failFolderPreparation(attempt, error: error)
                finishArchiveSendPreparation(attempt)
            }
            if let attempt = branchMemory { finishMemoryPreparation(attempt) }
            guard branchOperationOwner == branchOwner else { return }
            branchOperationOwner = nil; branchTask = nil
            if branchFolderPreparation == nil { state = .failed; errorMessage = Self.message(error) }
            return
        }

        let requestID = UUID().uuidString.lowercased()
        let owner = NativeChatRunOwner(
            paneID: paneID, threadID: branch.id,
            selectionGeneration: selectionGeneration, requestID: requestID
        )
        let assistantMessageID = UUID()
        let request: NativeRuntimeGenerateRequest
        let workspaceRun: NativeWorkspaceRunBinding?
        let invocation: RuntimeInvocation
        let accounting: NativeChatContextAccounting?
        do {
            guard library.canMutate else { throw NativeChatLibraryServiceError.blockedBeforeAdmission }
            // Only the selected connected adapter's explicit capability admits
            // subscription project tools; text-only adapters keep their route.
            workspaceRun = configuration.admitsWorkspaceBinding ? try workspaceBinding?() : nil
            let memoryRun = configuration.provider.kind.isSubscription || !configuration.admitsModelTools ? nil : try memoryBindingForSend(
                workspace: workspaceRun, browser: browserTarget, fileAssistance: nil)
            let dispatch = NativeChatContextAccounting.Dispatch(
                requestID: requestID, providerID: configuration.provider.providerId,
                modelID: configuration.provider.modelId)
            if let attempt = branchFolderPreparation { try validateArchiveTargetIntent(attempt) }
            let planned = try branchFolderCapture.map {
                try planFolderContext($0, thread: branchThread, prompt: prompt,
                    configuration: configuration, dispatch: dispatch,
                    excludingPromptMessageID: promptMessageID)
            } ?? planContext(
                thread: branchThread, prompt: prompt,
                configuration: configuration,
                dispatch: dispatch,
                excludingPromptMessageID: promptMessageID)
            let runtimeContextPolicy = try planned.accounting.capacityPolicy.map {
                try NativeRuntimeContextPolicy(resolution: $0)
            }
            request = try NativeRuntimeGenerateRequest(requestID: requestID,
                prompt: prompt,
                history: try planned.history(),
                provider: configuration.provider, timeout: timeout,
                maximumOutputTokens: planned.maximumOutputTokens,
                contextPolicy: runtimeContextPolicy,
                criticalStateExpectation: planned.criticalStateExpectation,
                expandedFrameAuthorization: try Self.expandedFrameAuthorization(
                    for: planned.accounting.capacityPolicy,
                    provider: configuration.provider,
                    apiKey: configuration.apiKey),
                apiKey: configuration.apiKey,
                workspace: configuration.provider.kind.isSubscription ? nil : workspaceRun?.configuration,
                memory: memoryRun?.configuration,
                subscriptionConnectionID: configuration.subscriptionConnectionID,
                subscriptionPurpose: planned.subscriptionPurpose,
                reasoningEffort: configuration.reasoningEffort,
                browserBinding: bindBrowserTarget(browserTarget, configuration: configuration,
                    workspace: workspaceRun), memoryBinding: memoryRun,
                extensionBinding: try extensionBinding(for: branchThread.project, requestID: requestID,
                    configuration: configuration, owner: owner, prompt: prompt))
            try Self.preflightDurableHistory(request)
            accounting = planned.accounting.recordingSubscriptionPreparation(
                admissions: branchFolderPreparation?.summaryAdmissions ?? 0, purpose: planned.subscriptionPurpose)
            invocation = try reserveInvocation(request, binding: workspaceRun, owner: owner, library: library)
        } catch {
            branchOperationOwner = nil
            branchTask = nil
            state = .failed
            errorMessage = Self.message(error)
            return
        }

        runOwner = owner
        preparedRun = invocation.prepared.map { (owner, $0) }
        state = .preparing(requestID: requestID)
        browserCancellation = request.browserBinding.map { (request.requestID, $0) }
        workspaceCancellation = workspaceRun.map { (requestID, $0.cancellationIntent) }
        defer {
            // A Stop during startExecution can return before any provider
            // producer exists. The preparation task must finish its own UI.
            finishPreparedPresentation(owner: owner, library: library, prepared: invocation.prepared)
            if branchOperationOwner == branchOwner {
                branchOperationOwner = nil
                branchTask = nil
            }
        }
        do {
            let (committed, _) = try await library.startExecution(
                branch: branch,
                promptMessageID: promptMessageID,
                prompt: prompt,
                assistantMessageID: assistantMessageID,
                provider: request.provider,
                owner: owner
            )
            try library.configureResponseLimit(owner: owner, maximumResponseBytes:
                request.usesGenerationIdleTimeout ? NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes :
                    NativeChatLibraryLimits.maximumMessageBytes)
            guard branchOperationOwner == branchOwner,
                  selectedThreadID == branch.id,
                  runOwner == owner,
                  state == .preparing(requestID: requestID),
                  library.isCurrent(owner) else {
                cancelPrepared(invocation.prepared, owner: owner, library: library)
                _ = await persistTerminalCancellation(owner: owner, library: library)
                library.releaseRun(owner)
                return
            }
            present(committed)
            branchOperationOwner = nil
            branchTask = nil
            state = .running(requestID: requestID)
            provisionalAccounting = accounting.map { (owner, $0) }
            task = try library.startOwnedRun(owner) { [weak self, weak library] in
                guard let self, let library else { return }
                await runCommittedProvider(request, configuration: configuration, owner: owner,
                    library: library, workspaceRun: workspaceRun, invocation: invocation)
            }
        } catch {
            discardProvisionalAccounting(for: owner)
            library.freezeResponse(owner: owner)
            cancelPrepared(invocation.prepared, owner: owner, library: library)
            let cancelled = wasCancelled(error, request: request)
            let failure = await persistProviderFailure(error, configuration: configuration,
                owner: owner, library: library, prepared: invocation.prepared, cancelled: cancelled, hadTransientFileContext: request.fileAssistance != nil)
            library.releaseRun(owner)
            guard branchOperationOwner == branchOwner else { return }
            branchOperationOwner = nil
            branchTask = nil
            if cancelled {
                if failure.persisted, invocation.prepared != nil || !library.isCurrent(owner) {
                    completeCancellation(owner.requestID)
                } else if library.isCurrent(owner) {
                    presentTerminalPersistenceFailure(owner: owner, library: library)
                }
            } else if failure.persisted {
                clearPrepared(owner)
                runOwner = nil
                state = .failed
                let formattedError = failure.contextRejectionMessage ?? Self.failureMessage(error, request: request, engineEstimatedInputTokens: self.engineEstimatedInputTokens)
                        errorMessage = formattedError
                        errorIsContextLimit = NativeContextLimitErrorPresentation.isContextLimitError(error)
                        if errorIsContextLimit { contextLimitErrorByExecutionID[request.requestID] = formattedError }
            }
        }
    }

    private func runCommittedProvider(
        _ request: NativeRuntimeGenerateRequest,
        configuration: NativeModelConfiguration,
        owner: NativeChatRunOwner,
        library: NativeChatLibraryService,
        workspaceRun: NativeWorkspaceRunBinding?,
        invocation: RuntimeInvocation
    ) async {
        defer {
            discardProvisionalAccounting(for: owner)
            finishPreparedPresentation(owner: owner, library: library, prepared: invocation.prepared)
        }
        do {
            var reportedModelID: String?
            var reply = NativeReceivedChatReply()
            var reasoningReply = NativeReceivedChatReply()
            for try await event in events(for: invocation) {
                guard isCurrent(owner, library: library) else {
                    cancelPrepared(invocation.prepared, owner: owner, library: library)
                    _ = await persistTerminalCancellation(owner: owner, library: library)
                    return
                }
                guard request.memoryBinding?.grantPublication.isCurrent != false else {
                    streamingResponse = ""
                    throw NativeRuntimeError.cancelled
                }
                guard try shouldDeliverBufferedClaudeEvent(request, binding: workspaceRun) else { continue }
                publishProvisionalAccounting(for: owner)
                switch event {
                case .waitingForConnection(let connection):
                    waitingConnection = connection
                case .accepted:
                    waitingConnection = nil
                    toolActivity = nil
                    retainContextAccounting(invocation.prepared, owner: owner)
                    break
                case .contextProgress(let progress):
                    guard state == .running(requestID: request.requestID), !Task.isCancelled else { break }
                    contextProgress = progress
                case .requestWitness:
                    retainContextAccounting(invocation.prepared, owner: owner)
                case .contextSettled:
                    contextProgress = nil
                    retainContextAccounting(invocation.prepared, owner: owner)
                case .toolActivity(let name, let path), .workspaceToolActivity(let name, let path, _, _):
                    toolActivity = Self.activityLabel(tool: name, path: path)
                case .answeringModel(let modelID):
                    reportedModelID = modelID
                case .reasoningDelta(let text):
                    await recordSkillUse(request, owner: owner, library: library)
                    let visible = reasoningReply.append(text, retainingTrailingWhitespace: true)
                    if !visible.isEmpty { try admitReasoning(visible, maximumBytes: request.maximumResponseTextBytes) }
                case .delta(let text):
                    await recordSkillUse(request, owner: owner, library: library)
                    let visible = reply.append(text)
                    if !visible.isEmpty { try admitVisibleResponse(visible, owner: owner, library: library) }
                case .toolReceiptDelivered:
                    refreshFromLibrary()
                case .completed, .fileProposal:
                    await recordSkillUse(request, owner: owner, library: library)
                    library.freezeResponse(owner: owner)
                    let completion = try prepareCompletion(event, request: request, lease: nil, received: reply, reasoningReply: reasoningReply)
                    let committed = try await library.completeExecution(
                        text: completion.text,
                        finishReason: completion.finishReason,
                        usage: completion.usage,
                        owner: owner,
                        memoryCitation: memoryCitation(request, text: completion.text), reasoning: completion.reasoning,
                        localTaskHandoff: completion.handoff, publicationFence: request.memoryBinding?.selectionFence ?? (request.provider.kind == .claude ? workspaceRun?.publicationFence : nil)
                    )
                    guard isCurrent(owner, library: library), state == .running(requestID: request.requestID), !Task.isCancelled else { return }
                    try validateClaudeDelivery(request, binding: workspaceRun)
                    present(committed)
                    if let assistantID = committed.messages.last?.id {
                        rememberAnsweringModel(reportedModelID, messageID: assistantID, request: request)
                    }
                    streamingResponse = ""
                    state = .idle
                    clearPrepared(owner)
                    refreshServerLimitAfterReply(request, prepared: invocation.prepared)
                    runOwner = nil
                    task = nil
                    return
                }
            }
            try validateClaudeDelivery(request, binding: workspaceRun)
            throw NativeRuntimeError.runtimeFailure(
                code: "ended-without-response",
                message: "The local model runtime ended without a response."
            )
        } catch {
            library.freezeResponse(owner: owner)
            if await completeClaudeAgentFallback(error, request: request, workspace: workspaceRun,
                                                 owner: owner, library: library) { return }
            let cancelled = wasCancelled(error, request: request)
            let failure = await persistProviderFailure(error, configuration: configuration,
                owner: owner, library: library, prepared: invocation.prepared, cancelled: cancelled, hadTransientFileContext: request.fileAssistance != nil)
            guard failure.persisted else { return }
            guard isCurrent(owner, library: library) else { return }
            streamingResponse = ""
            if cancelled {
                completeCancellation(owner.requestID)
            } else {
                state = .failed
                let formattedError = failure.contextRejectionMessage ?? Self.failureMessage(error, request: request, engineEstimatedInputTokens: self.engineEstimatedInputTokens)
                        errorMessage = formattedError
                        errorIsContextLimit = NativeContextLimitErrorPresentation.isContextLimitError(error)
                        if errorIsContextLimit { contextLimitErrorByExecutionID[request.requestID] = formattedError }
                clearPrepared(owner)
                runOwner = nil
                task = nil
            }
        }
    }

    private func admitReasoning(_ text: String, maximumBytes: Int) throws {
        guard text.utf8.count <= maximumBytes - streamingReasoning.utf8.count - streamingResponse.utf8.count else {
            throw NativeRuntimeError.outputTooLarge
        }
        streamingReasoning += text
    }

    /// Publication follows service admission so Stop never loses a visible tail.
    private func admitVisibleResponse(
        _ text: String, owner: NativeChatRunOwner, library: NativeChatLibraryService
    ) throws {
        guard library.supportsResponseCheckpoints else {
            streamingResponse += text
            return
        }
        let admitted = try library.admitResponseDelta(text, owner: owner)
        guard isCurrent(owner, library: library), state == .running(requestID: owner.requestID) else {
            throw NativeRuntimeError.cancelled
        }
        streamingResponse = admitted.content
        if admitted.isTruncated { throw NativeRuntimeError.outputTooLarge }
    }

    private func cancelFailedProvider(owner: NativeChatRunOwner, prepared: NativePreparedRuntimeRun?) async {
        if workspaceCancellation?.requestID == owner.requestID { workspaceCancellation?.intent.cancel() }
        if let prepared { cancelPrepared(prepared, owner: owner, library: library) }
        else { await runtime.cancel(requestID: owner.requestID) }
    }

    /// A failed checkpoint owns its storage retry in the library. Close the exact
    /// pane run synchronously; cleanup is retained without awaiting this callback.
    func responseCheckpointFailed(owner: NativeChatRunOwner) {
        guard runOwner == owner, selectedThreadID == owner.threadID,
              selectionGeneration == owner.selectionGeneration else { return }
        _ = invalidateRun()
        if state != .closed { state = .failed }
        errorMessage = NativeChatLibraryServiceError.terminalPersistenceFailed.localizedDescription
    }

    private func isCurrent(_ owner: NativeChatRunOwner, library: NativeChatLibraryService) -> Bool {
        runOwner == owner && selectedThreadID == owner.threadID &&
        selectionGeneration == owner.selectionGeneration &&
        (state == .preparing(requestID: owner.requestID) || state == .running(requestID: owner.requestID) ||
         state == .cancelling(requestID: owner.requestID)) && library.isCurrent(owner)
    }

    private func isPreparing(_ owner: NativeChatRunOwner, library: NativeChatLibraryService) -> Bool {
        runOwner == owner && selectedThreadID == owner.threadID &&
        selectionGeneration == owner.selectionGeneration &&
        state == .preparing(requestID: owner.requestID) && library.isCurrent(owner)
    }

    private func completeCancellation(_ requestID: String, afterDrain: Bool = false) {
        guard state == .preparing(requestID: requestID) || state == .running(requestID: requestID) ||
                state == .cancelling(requestID: requestID) else { return }
        // The runtime can report cancellation directly from .running. Clear
        // only after the exact-request guard so an obsolete completion cannot
        // erase a newer run's accounting.
        contextAccounting = nil
        provisionalAccounting = nil
        streamingResponse = ""
        errorMessage = nil
        // Legacy Stop waits for its join owner. Prepared Stop can finish its
        // presentation after saving; its retained owner continues to gate runs.
        if state == .cancelling(requestID: requestID), !afterDrain,
           runOwner.flatMap({ preparedHandle($0) }) == nil,
           standaloneRun?.requestID != requestID { return }
        if let unsent = unsentPrompt, unsent.owner == runOwner, unsent.owner.requestID == requestID {
            unsentPrompt?.stopped = true
        }
        if let owner = runOwner { clearPrepared(owner) }
        if userStoppedStandaloneRequestID == requestID {
            userStoppedStandaloneRequestID = nil
            errorMessage = NativeRuntimeFailurePresentation.userStopped
        }
        state = .idle
        runOwner = nil
        task = nil
        restoreUnsentPrompt()
    }

    /// The library released `owner`. Only its exact send can update presentation.
    func libraryDidReleaseRun(_ owner: NativeChatRunOwner, contextAccounting: NativeRuntimeContextAccountingSnapshot? = nil) {
        updateSubscriptionDispatch(contextAccounting, owner: owner)
        if pendingClaudeAgentFallback == owner {
            pendingClaudeAgentFallback = nil
            if selectedThreadID == owner.threadID, selectionGeneration == owner.selectionGeneration {
                if runOwner == owner, state == .running(requestID: owner.requestID) {
                    clearPrepared(owner)
                    runOwner = nil
                    task = nil
                    state = .idle
                }
                // Stop can finish presentation after the fixed reply commits.
                if runOwner == nil, state == .idle, !presentationIsDetached {
                    claudeAgentFallback?(owner.threadID, owner.selectionGeneration)
                }
            }
        }
        guard unsentPrompt?.owner == owner else { return }
        restoreUnsentPrompt()
    }

    /// Keep raw input until `beginExecution` is durable. A stopped owner can
    /// restore only its unchanged revision after release: release refuses
    /// while a start is unresolved, retained for recovery, still `.running`,
    /// or its prepared cleanup is unsettled or unacknowledged, so a released
    /// owner whose user message is absent never committed. Retained until that
    /// release, then decided once. Never overwrite a new draft, restore while
    /// another run is active, or restore into another selection.
    private func restoreUnsentPrompt() {
        guard let unsent = unsentPrompt, unsent.stopped, let library,
              !library.isCurrent(unsent.owner) else { return }
        unsentPrompt = nil
        let owner = unsent.owner
        guard state == .idle, runOwner == nil, draftValue.isEmpty, draftRevision == unsent.revision,
              selectedThreadID == owner.threadID, selectionGeneration == owner.selectionGeneration,
              let thread = library.thread(id: owner.threadID),
              !thread.messages.contains(where: { $0.id == unsent.userMessageID }) else { return }
        draft = unsent.prompt
    }

    private func persistTerminalCancellation(
        owner: NativeChatRunOwner,
        library: NativeChatLibraryService
    ) async -> Bool {
        guard library.requiresTerminalization(owner) else { return true }
        do {
            let committed = try await library.terminalizeExecution(owner: owner, status: .cancelled,
                unfinishedReasoning: reasoningForTerminal(owner))
            presentIfOwned(committed, owner: owner)
            return true
        } catch {
            presentTerminalPersistenceFailure(owner: owner, library: library)
            return false
        }
    }

    private func persistProviderFailure(
        _ error: Error,
        configuration: NativeModelConfiguration,
        owner: NativeChatRunOwner,
        library: NativeChatLibraryService,
        prepared: NativePreparedRuntimeRun?,
        cancelled: Bool,
        hadTransientFileContext: Bool = false
    ) async -> (persisted: Bool, contextRejectionMessage: String?) {
        if cancelled { cancelPrepared(prepared, owner: owner, library: library) }
        let recordedError: Error = (error as? NativeClaudeReportedAPIError)?.failure ?? error
        // Reserve the exact terminal and frozen text before proof retirement or
        // cleanup can suspend. Quit/Delete must join it, never relabel it.
        let terminal: Result<Task<NativeChatThreadRecord, Error>, Error>? = library.requiresTerminalization(owner)
            ? Result {
                try library.prepareTerminalExecution(owner: owner, status: cancelled ? .cancelled : .error,
                    failureCode: cancelled ? nil : Self.failureCode(recordedError, hadTransientFileContext: hadTransientFileContext),
                    failureDiagnostic: cancelled ? nil : NativeRuntimeFailurePresentation.savedDiagnostic(
                        for: recordedError, includeLocalNetworkEndpoint: !hadTransientFileContext),
                    unfinishedReasoning: reasoningForTerminal(owner))
            } : nil
        // Selection/Stop may have superseded presentation, but the rejection
        // still belongs to this immutable route and must withdraw its proof.
        let contextRejectionMessage = await withdrawRejectedContextProof(error, configuration: configuration)
        if !cancelled { await cancelFailedProvider(owner: owner, prepared: prepared) }
        guard let terminal else { return (true, contextRejectionMessage) }
        do {
            let committed = try await terminal.get().value
            presentIfOwned(committed, owner: owner)
            return (true, contextRejectionMessage)
        } catch {
            presentTerminalPersistenceFailure(owner: owner, library: library)
            return (false, contextRejectionMessage)
        }
    }

    private func reasoningForTerminal(_ owner: NativeChatRunOwner) -> String? {
        guard runOwner == owner, selectedThreadID == owner.threadID, selectionGeneration == owner.selectionGeneration,
              !streamingReasoning.isEmpty else { return nil }
        return streamingReasoning
    }

    /// Only a provider's exact context rejection withdraws host-side evidence.
    /// This callback never selects a route, grants capacity, or retries a send.
    private func withdrawRejectedContextProof(
        _ error: Error, configuration: NativeModelConfiguration
    ) async -> String? {
        guard !configuration.provider.kind.isSubscription,
              let runtimeError = error as? NativeRuntimeError,
              case .runtimeFailure(let code, _, let provider) = runtimeError,
              code == "provider-context-exceeded" else { return nil }
        do {
            guard try await invalidateContextProof(configuration) else { return nil }
            return "The request hit a context limit. Chat has returned to its conservative budget. Verify Context Capacity again before sending larger requests." + (provider?.notice ?? "")
        } catch {
            return "The request hit a context limit. Verification was withdrawn for this session, but Fusion could not save that change. Verify Context Capacity again before sending larger requests." + (provider?.notice ?? "")
        }
    }

    private func presentTerminalPersistenceFailure(
        owner: NativeChatRunOwner,
        library: NativeChatLibraryService
    ) {
        guard library.isCurrent(owner), runOwner == owner,
              selectedThreadID == owner.threadID,
              selectionGeneration == owner.selectionGeneration else { return }
        switch state {
        case .preparing(let requestID), .running(let requestID), .cancelling(let requestID):
            guard requestID == owner.requestID else { return }
        case .idle, .branching, .failed, .closed:
            return
        }
        // Stop already froze the visible reply. Leave it on screen until
        // recovery publishes a saved response for this exact turn.
        if state == .cancelling(requestID: owner.requestID), hasDisplayedStreamingResponse {
            stoppedPreviewOwner = owner
        } else {
            streamingResponse = ""
        }
        state = .failed
        errorMessage = NativeChatLibraryServiceError.terminalPersistenceFailed.localizedDescription
        clearPrepared(owner)
        runOwner = nil
        task = nil
    }

    private static func failureCode(_ error: Error, hadTransientFileContext: Bool = false) -> NativeChatExecutionFailureCode {
        if error is NativeClaudeWorkspaceProtocolFailure { return .protocolFailure }
        if let storage = error as? NativeChatLibraryError {
            switch storage {
            case .documentTooLarge, .messageLimit, .executionLimit:
                return .storageLimit
            default:
                return .storageFailure
            }
        }
        guard let runtime = error as? NativeRuntimeError else { return .responseFailure }
        if case .runtimeFailure(let code, _, _) = runtime {
            switch code {
            case "tool-call-invalid", "tool-call-arguments-invalid": return .toolArgumentsInvalid
            case "provider-tool-invalid-streak": return .toolInvalidStreak
            default: break
            }
        }
        if !hadTransientFileContext, case .runtimeFailure(let code, _, let provider) = runtime,
           code == "provider-connection-failed-before-request", provider?.providerOutputObserved == false,
           provider?.localNetworkEndpoint == true {
            return .providerConnectionFailedBeforeRequest
        }
        if case .runtimeFailure(let code, _, let provider) = runtime,
           provider?.providerOutputObserved == false && (code.hasPrefix("provider-") || code == "timeout") {
            return hadTransientFileContext ? .providerFailedWithoutReplayableContext : .providerFailedWithoutOutput
        }
        return switch runtime {
        case .runtimeUnavailable, .busy, .projectAccessPreparing: .runtimeUnavailable
        case .launchFailed: .launchFailure
        case .writeFailed: .writeFailure
        case .authenticationFailed: .authenticationFailure
        case .outputTooLarge, .frameTooLarge: .outputLimit
        case .timedOut: .timeout
        case .childExited: .childExit
        case .runtimeFailure(let code, _, _):
            switch code {
            case "tool-history-save-failed": .storageFailure
            case "response-event-buffer-overflow": .responseFailure
            case "provider-output-incomplete": .providerOutputIncomplete
            case "provider-stream-disconnected": .providerStreamDisconnected
            case "provider-connection-failed-before-request": .providerConnectionFailedBeforeRequest
            // A stream that ended without a final event is saved the same way as a
            // child exit, so its partial answer is shown as Interrupted.
            case "codex-text-process-exit", "claude-text-process-exit",
                 "codex-text-connection-dropped", "claude-text-missing-result": .childExit
            default: .providerFailure
            }
        case .cancelled: .responseFailure
        case .invalidRequest, .replayedHandshake, .foreignSession, .replayedResponse,
             .invalidResponseSequence, .unsupportedVersion, .unsupportedContextPolicy, .unsupportedTurnOutputBudget, .unsafeCapabilities, .claudeTextProtocolRejected,
             .malformedResponse, .claudeMalformedResponse, .unexpectedEvent, .foreignResponse:
            .protocolFailure
        }
    }

    private func invalidateRun() -> Task<Void, Never>? {
        retryableAttachments = nil
        creatorContinuation = nil
        browserCancellation?.binding.cancel()
        if let attempt = archiveSendPreparation {
            fileAssistance?.invalidate()
            cancelArchiveSendPreparation()
            let original = attempt.task
            archiveSendPreparation = nil
            if selectionGeneration < UInt64.max { selectionGeneration += 1 } else { state = .closed }
            let cancellationID = UUID()
            let cancellation = Task { [weak self] in
                await original?.value
                self?.invalidationTasks.removeValue(forKey: cancellationID)
            }
            invalidationTasks[cancellationID] = PendingInvalidation(threadID: attempt.threadID, task: cancellation)
            return cancellation
        }
        if let attempt = memoryPreparation {
            fileAssistance?.invalidate()
            cancelMemoryPreparation()
            let original = memoryTask
            memoryPreparation = nil; memoryTask = nil
            if selectionGeneration < UInt64.max { selectionGeneration += 1 } else { state = .closed }
            let cancellationID = UUID()
            let cancellation = Task { [weak self] in
                await original?.value
                self?.invalidationTasks.removeValue(forKey: cancellationID)
            }
            invalidationTasks[cancellationID] = PendingInvalidation(threadID: attempt.source.thread.id, task: cancellation)
            return cancellation
        }
        if let owner = runOwner { library?.freezeResponse(owner: owner) }
        fileAssistance?.invalidate()
        let owner = runOwner
        let standalone = standaloneRun
        let requestID: String?
        switch state {
        case .preparing(let id), .running(let id), .cancelling(let id): requestID = id
        default: requestID = owner?.requestID ?? standalone?.requestID
        }
        if let standalone,
           standalone.producerState == .reserved || standalone.producerState == .attached {
            standalone.requestCancellation()
            retainStandaloneAccounting(standalone)
        }
        if selectionGeneration < UInt64.max {
            selectionGeneration += 1
        } else {
            // Exhaustion closes publication, but does not abandon owned cleanup.
            state = .closed
        }
        let running = task
        let prepared = owner.flatMap { preparedHandle($0) }
        if let owner {
            cancelPrepared(prepared, owner: owner, library: library)
            clearPrepared(owner)
        }
        task?.cancel(); task = nil; runOwner = nil
        streamingResponse = ""
        guard requestID != nil || running != nil || owner != nil else { return nil }
        let cancellationID = UUID()
        let cancellation = Task { [runtime, weak library, weak self] in
            if prepared == nil, standalone == nil {
                if let requestID { await runtime.cancel(requestID: requestID) }
                await running?.value
            }
            if let owner { library?.releaseRun(owner) }
            self?.invalidationTasks.removeValue(forKey: cancellationID)
        }
        invalidationTasks[cancellationID] = PendingInvalidation(
            threadID: owner?.threadID ?? standalone?.threadID,
            task: cancellation
        )
        return cancellation
    }

    private func invalidateBranchOperation() -> Task<Void, Never>? {
        let owner = branchOperationOwner, operation = branchTask
        branchOperationOwner = nil
        branchTask = nil
        if let owner { library?.cancelBranchConfirmation(id: owner.confirmationID) }
        operation?.cancel()
        guard owner != nil || operation != nil else { return nil }
        let cancellationID = UUID()
        let cancellation = Task { [weak self] in
            await operation?.value
            self?.invalidationTasks.removeValue(forKey: cancellationID)
        }
        invalidationTasks[cancellationID] = PendingInvalidation(
            threadID: owner?.sourceThreadID,
            task: cancellation
        )
        return cancellation
    }

    private func invalidateBranchConfirmations(sourceThreadID: UUID? = nil) {
        if sourceThreadID == nil || archiveBranchCapture?.threadID == sourceThreadID {
            archiveBranchCapture = nil
        }
        let stale = branchConfirmations.values.filter {
            sourceThreadID == nil || $0.sourceThreadID == sourceThreadID
        }
        for confirmation in stale {
                branchConfirmations.removeValue(forKey: confirmation.id)
            library?.cancelBranchConfirmation(id: confirmation.id)
        }
    }

    var assistanceScope: NativeFileAssistanceStore.Scope {
        .init(windowID: fileAssistance?.windowID ?? UUID(), paneID: paneID,
              threadID: selectedThreadID, selectionGeneration: selectionGeneration)
    }

    private func memoryCitation(_ request: NativeRuntimeGenerateRequest, text: String) -> NativeMemoryCitationReceipt? {
        guard let published = request.memoryBinding?.citationReceipt() else { return nil }
        return NativeMemoryCitationReceipt.capture(vaultID: published.vaultID, paths: published.paths, text: text)
    }

    private struct Completion {
        let text: String
        let finishReason: String?
        let usage: NativeRuntimeTokenUsage?
        let marker: NativeChatFileAssistanceMarker?
        var reasoning: String? = nil
        var handoff: String? = nil
    }

    private func completeClaudeAgentFallback(_ error: Error, request: NativeRuntimeGenerateRequest,
                                             workspace: NativeWorkspaceRunBinding?, owner: NativeChatRunOwner,
                                             library: NativeChatLibraryService) async -> Bool {
        guard let fallback = error as? NativeClaudeWorkspaceCapabilityUnavailable,
              request.provider.kind == .claude, workspace != nil,
              streamingResponse.isEmpty, streamingReasoning.isEmpty,
              state == .running(requestID: owner.requestID), !Task.isCancelled,
              isCurrent(owner, library: library) else { return false }
        do {
            // The failed workspace fence is revoked. This new fence authorizes only
            // the fixed local completion after the original child has drained.
            let local = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
            let committed = try await library.completeExecution(text: fallback.message, finishReason: "stop",
                usage: nil, owner: owner, publicationFence: local)
            guard isCurrent(owner, library: library), state == .running(requestID: owner.requestID),
                  !Task.isCancelled else { return true }
            present(committed)
            streamingResponse = ""
            // Release proves producer return, cleanup and acknowledgment before
            // exposing the plain-chat fallback as ready for another Send.
            pendingClaudeAgentFallback = owner
            return true
        } catch { return false }
    }

    private func prepareCompletion(_ event: NativeRuntimeEvent, request: NativeRuntimeGenerateRequest,
                                   lease: NativeFileAssistanceStore.RunLease?,
                                   received: NativeReceivedChatReply,
                                   reasoningReply: NativeReceivedChatReply) throws -> Completion {
        guard state == .running(requestID: request.requestID), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
        let reasoning = streamingReasoning + reasoningReply.remainingVisibleText()
        switch event {
        case .completed(let text, let reason, let usage):
            guard lease == nil, request.fileAssistance == nil else { throw NativeFileAssistanceStore.Failure.invalidProposal }
            var finalReply = text.isEmpty ? received : NativeReceivedChatReply()
            let publicText = text.isEmpty ? streamingResponse : finalReply.append(text)
            let content = NativeChatReasoningContent(publicText + finalReply.remainingVisibleText(), reasoning: reasoning)
            let handoff = finalReply.handoff(adding: reasoningReply)
            guard !content.answer.isEmpty || content.reasoning != nil else {
                throw NativeRuntimeError.runtimeFailure(code: "empty-response", message: "The local model returned an empty response.")
            }
            return .init(text: content.answer, finishReason: reason, usage: usage, marker: nil,
                         reasoning: content.reasoning, handoff: handoff)
        case .fileProposal(let text, let reason, let usage, let proposal):
            guard let lease, let fileAssistance, request.fileAssistance == lease.context,
                  ["stop", "tool-calls"].contains(reason ?? ""),
                  text.utf8.count <= NativeRuntimeProtocolV2.maximumFileTextBytes,
                  text.utf8.elementsEqual(received.rawFileReply.utf8) else { throw NativeFileAssistanceStore.Failure.invalidProposal }
            try fileAssistance.stage(proposal, lease: lease, requestID: request.requestID)
            let publicText = streamingResponse + received.remainingVisibleText()
            return .init(text: publicText.isEmpty ? "File proposal ready for review." : publicText,
                finishReason: reason, usage: usage, marker: .proposalGenerated,
                reasoning: reasoning.isEmpty ? nil : reasoning,
                handoff: received.handoff(adding: reasoningReply))
        default: throw NativeFileAssistanceStore.Failure.invalidProposal
        }
    }

    /// Claude MainActor delivery boundary: buffered events remain revocable
    /// after the child settles and before this pane updates its presentation.
    private func shouldDeliverBufferedClaudeEvent(_ request: NativeRuntimeGenerateRequest,
                                                  binding: NativeWorkspaceRunBinding?) throws -> Bool {
        guard request.provider.kind == .claude, let binding else { return true }
        try Task.checkCancellation()
        guard state == .running(requestID: request.requestID) else { throw NativeRuntimeError.cancelled }
        // Error cleanup revokes publication before the stream's terminal error
        // reaches this consumer. Discard queued events, retaining the original
        // iterator so its failure is not replaced with a fabricated user Stop.
        // Callers verify exact ownership first; no revoked event is presented.
        return binding.publicationFence.authorize(grantID: binding.configuration.grantId)
    }

    private func validateClaudeDelivery(_ request: NativeRuntimeGenerateRequest,
                                              binding: NativeWorkspaceRunBinding?) throws {
        guard request.provider.kind == .claude, let binding else { return }
        guard binding.publicationFence.authorize(grantID: binding.configuration.grantId) else {
            throw NativeRuntimeError.cancelled
        }
    }

    private struct RuntimeInvocation {
        let request: NativeRuntimeGenerateRequest
        let generation: UInt64
        let threadID: UUID?
        let binding: NativeWorkspaceRunBinding?
        let handler: NativeWorkspaceToolHandler?
        let subscription: NativeSubscriptionRunBinding?
        var prepared: NativePreparedRuntimeRun?
        var usageAdmission: NativeModelUsageAdmission?
    }

    private func reserveInvocation(_ request: NativeRuntimeGenerateRequest,
                                   binding: NativeWorkspaceRunBinding?, owner: NativeChatRunOwner,
                                   library: NativeChatLibraryService) throws -> RuntimeInvocation {
        if library.usesFolderStorage, !library.supportsToolHistory,
           binding != nil || request.browserBinding != nil {
            throw NativeRuntimeError.invalidRequest(
                "This chat store cannot save project or browser tool receipts yet. Use a chat without tool access.")
        }
        let historyBinding: NativeWorkspaceRunBinding?
        if let binding, library.supportsToolHistory {
            historyBinding = binding.withChatHistoryBridge(NativeChatToolHistoryCapture.bridge(
                library: library, owner: owner, tracksPublication: request.provider.kind.isSubscription))
        } else {
            historyBinding = binding
        }
        let request = library.supportsToolHistory && request.browserBinding != nil
            ? request.withBrowserChatHistoryBridge(NativeBrowserChatHistoryCapture.bridge(library: library, owner: owner))
            : request
        var invocation = try makeInvocation(request, binding: historyBinding)
        invocation.usageAdmission = try reserveModelUsage(for: request)
        // Capture support exactly once. Admission/permission errors never choose
        // the legacy route; the library owns a prepared handle before any await.
        let supportsPreparedRuns = runtime.supportsPreparedRuns(for: request)
        guard request.contextPolicy == nil || supportsPreparedRuns else {
            throw NativeRuntimeError.unsupportedContextPolicy
        }
        if supportsPreparedRuns {
            let handler = invocation.handler, subscription = invocation.subscription
            try library.reserveRun(owner) { [runtime] in
                let prepared = try runtime.prepareRun(for: request, toolHandler: handler,
                    subscriptionBinding: subscription,
                    workspaceBinding: request.provider.kind.isSubscription ? nil : historyBinding)
                invocation.prepared = prepared
                return prepared
            }
        } else {
            try library.reserveRun(owner)
        }
        if let prepared = invocation.prepared { registerSubscriptionDispatch(prepared, request: request, owner: owner) }
        return invocation
    }

    /// Side chat needs exact prepared ownership so close can drain the vendor run.
    private func prepareStandaloneInvocation(
        _ request: NativeRuntimeGenerateRequest,
        binding: NativeWorkspaceRunBinding?
    ) throws -> RuntimeInvocation {
        var invocation = try makeInvocation(request, binding: binding)
        invocation.usageAdmission = try reserveModelUsage(for: request)
        guard request.contextPolicy != nil || (sideChatSeed != nil && request.provider.kind.isSubscription)
        else { return invocation }
        let supportsPreparedRuns = runtime.supportsPreparedRuns(for: request)
        guard supportsPreparedRuns else { throw NativeRuntimeError.unsupportedContextPolicy }
        invocation.prepared = try runtime.prepareRun(
            for: request,
            toolHandler: invocation.handler,
            subscriptionBinding: invocation.subscription,
            workspaceBinding: binding
        )
        return invocation
    }

    private func standaloneRunDidChange(_ owner: NativeStandaloneRuntimeRun) {
        guard standaloneRun === owner else { return }
        retainStandaloneAccounting(owner)
        standaloneCleanupRevision &+= 1
        if owner.isReleased { standaloneRun = nil }
    }

    private func beginSubscriptionDispatchGroup(provider: NativeLocalProviderKind) {
        subscriptionDispatchOwners.removeAll()
        subscriptionDispatchGroup = provider.isSubscription
            ? .init(id: UUID(), threadID: selectedThreadID, selectionGeneration: selectionGeneration) : nil
    }

    private func registerSubscriptionDispatch(_ prepared: NativePreparedRuntimeRun,
                                             request: NativeRuntimeGenerateRequest, owner: NativeChatRunOwner) {
        guard state != .closed, let group = subscriptionDispatchGroup, group.threadID == selectedThreadID,
              group.threadID == owner.threadID, group.selectionGeneration == selectionGeneration,
              owner.selectionGeneration == selectionGeneration, owner.paneID == paneID,
              prepared.requestID == owner.requestID, request.requestID == owner.requestID,
              let identity = NativeSubscriptionDispatchIdentity.capture(request),
              subscriptionDispatchOwners[owner] == nil, subscriptionDispatchOwners.count < 5 else { return }
        let summary = identity.purpose == .archiveSummary
        guard subscriptionDispatchOwners.values.filter({ ($0.identity.purpose == .archiveSummary) == summary }).count
                < (summary ? 4 : 1) else { return }
        // A routing handle is already owned, but its inner adapter may not have
        // resolved yet. Retain eligibility only; absence never fabricates a row.
        subscriptionDispatchOwners[owner] = (group.id, identity)
        updateSubscriptionDispatch(prepared.contextAccountingSnapshot(), owner: owner)
    }

    private func updateSubscriptionDispatch(_ accounting: NativeRuntimeContextAccountingSnapshot?, owner: NativeChatRunOwner) {
        guard state != .closed, var group = subscriptionDispatchGroup,
              let eligible = subscriptionDispatchOwners[owner], eligible.groupID == group.id,
              owner.paneID == paneID, owner.threadID == selectedThreadID,
              group.threadID == selectedThreadID, group.selectionGeneration == selectionGeneration,
              owner.selectionGeneration == selectionGeneration,
              accounting?.requestID == owner.requestID,
              let snapshot = accounting?.subscriptionDispatch, snapshot.identity == eligible.identity else { return }
        if let index = group.rows.firstIndex(where: { $0.identity == snapshot.identity }) {
            group.rows[index] = snapshot
        } else {
            guard group.rows.count < 5 else { return }
            let summary = snapshot.identity.purpose == .archiveSummary
            guard group.rows.filter({ ($0.identity.purpose == .archiveSummary) == summary }).count < (summary ? 4 : 1) else { return }
            group.rows.append(snapshot)
        }
        subscriptionDispatchGroup = group
    }

    private func retainStandaloneAccounting(_ owner: NativeStandaloneRuntimeRun) {
        guard standaloneRun === owner,
              owner.requestID == owner.prepared.requestID,
              selectedThreadID == owner.threadID,
              selectionGeneration == owner.selectionGeneration,
              state != .closed,
              let snapshot = owner.contextAccountingSnapshot(),
              snapshot.requestID == owner.requestID else { return }
        retainedContextAccounting = snapshot
    }

    private func isCurrentStandalone(_ owner: NativeStandaloneRuntimeRun) -> Bool {
        standaloneRun === owner && owner.requestID == owner.prepared.requestID &&
            selectionGeneration == owner.selectionGeneration && selectedThreadID == owner.threadID &&
            state == .running(requestID: owner.requestID) && !Task.isCancelled
    }

    private func preparedHandle(_ owner: NativeChatRunOwner) -> NativePreparedRuntimeRun? {
        preparedRun?.owner == owner ? preparedRun?.handle : nil
    }

    private func finishPreparedPresentation(owner: NativeChatRunOwner, library: NativeChatLibraryService,
                                            prepared: NativePreparedRuntimeRun?) {
        guard let prepared else { return }
        retainContextAccounting(prepared, owner: owner)
        if Task.isCancelled { cancelPrepared(prepared, owner: owner, library: library) }
        guard runOwner == owner, selectedThreadID == owner.threadID,
              selectionGeneration == owner.selectionGeneration,
              state == .cancelling(requestID: owner.requestID),
              !library.requiresTerminalization(owner) else { return }
        // A completion already committed when Stop arrived remains complete.
        refreshFromLibrary()
        completeCancellation(owner.requestID)
    }

    private func retainContextAccounting(_ prepared: NativePreparedRuntimeRun?, owner: NativeChatRunOwner) {
        updateSubscriptionDispatch(prepared?.contextAccountingSnapshot(), owner: owner)
        guard runOwner == owner, selectedThreadID == owner.threadID,
              selectionGeneration == owner.selectionGeneration, state != .closed,
              let snapshot = prepared?.contextAccountingSnapshot(),
              snapshot.requestID == owner.requestID else { return }
        retainedContextAccounting = snapshot
    }

    private func clearPrepared(_ owner: NativeChatRunOwner) {
        if preparedRun?.owner == owner {
            retainContextAccounting(preparedRun?.handle, owner: owner)
            preparedRun = nil
        }
    }

    private func cancelPrepared(_ prepared: NativePreparedRuntimeRun?, owner: NativeChatRunOwner,
                                library: NativeChatLibraryService?) {
        guard let prepared else { return }
        prepared.requestCancellation()
        retainContextAccounting(prepared, owner: owner)
        library?.cancelRun(owner)
    }

    private func events(for invocation: RuntimeInvocation) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        let request = invocation.request
        guard !Task.isCancelled, linkedPhoneRunIsCurrent?() != false, state == .running(requestID: request.requestID),
              selectionGeneration == invocation.generation, selectedThreadID == invocation.threadID else {
            return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.cancelled) }
        }
        // state didSet revokes prior publication. Install only after .running.
        if let binding = invocation.binding {
            activeWorkspacePublication?.revoke()
            binding.publicationFence.bindChatOutputOwner(.init(paneID: paneID, threadID: invocation.threadID,
                selectionGeneration: invocation.generation, requestID: request.requestID))
            activeWorkspacePublication = binding.publicationFence
        }
        return meteredEvents(request, admission: invocation.usageAdmission) { [runtime] in
            if let binding = invocation.binding,
               !binding.publicationFence.authorize(grantID: binding.configuration.grantId) {
                throw NativeChatProjectSendError(message: "Project access changed before Send. Your draft is kept. Send again.")
            }
            if let prepared = invocation.prepared { return prepared.events() }
            guard invocation.binding != nil else { return runtime.events(for: request) }
            return runtime.events(for: request, toolHandler: invocation.handler, subscriptionBinding: invocation.subscription,
                workspaceBinding: request.provider.kind.isSubscription ? nil : invocation.binding)
        }
    }

    private func makeInvocation(_ request: NativeRuntimeGenerateRequest,
                                binding: NativeWorkspaceRunBinding?) throws -> RuntimeInvocation {
        guard let binding else {
            guard !request.provider.kind.isSubscription || request.browserBinding == nil else {
                request.browserBinding?.cancel()
                throw NativeRuntimeError.invalidRequest("Browser tools with a subscription require existing project agent access. Allow project access, then send again.")
            }
            return RuntimeInvocation(request: request, generation: selectionGeneration, threadID: selectedThreadID, binding: nil, handler: nil, subscription: nil)
        }
        let generation = selectionGeneration, threadID = selectedThreadID
        let handler: NativeWorkspaceToolHandler = { [weak self] call, context in
            guard let owner = self else { return .init(success: false, output: "The task is no longer active.") }
            let permitted = await MainActor.run {
                owner.selectionGeneration == generation && owner.selectedThreadID == threadID &&
                    owner.state == .running(requestID: request.requestID) && owner.linkedPhoneRunIsCurrent?() != false
            }
            guard permitted, !Task.isCancelled else { return .init(success: false, output: "The task is no longer active.") }
            let result = await binding.handler(call, context)
            let stillPermitted = await MainActor.run {
                owner.selectionGeneration == generation && owner.selectedThreadID == threadID &&
                    owner.state == .running(requestID: request.requestID) && owner.linkedPhoneRunIsCurrent?() != false
            }
            guard stillPermitted, !Task.isCancelled else { return .init(success: false, output: "The task changed before this result could be shared.") }
            return result
        }
        let subscriptionBinding: NativeSubscriptionRunBinding?
        let toolHandler: NativeWorkspaceToolHandler?
        if request.provider.kind.isSubscription {
            guard let connectionID = request.subscriptionConnectionID else {
                throw NativeRuntimeError.unsafeCapabilities
            }
            subscriptionBinding = NativeSubscriptionRunBinding(
                requestID: request.requestID,
                subscriptionConnectionID: connectionID,
                workspace: binding,
                browser: request.browserBinding,
                isCurrent: { [weak self] in
                    guard let self else { return false }
                    return await MainActor.run {
                        self.selectionGeneration == generation && self.selectedThreadID == threadID &&
                            self.state == .running(requestID: request.requestID) && self.linkedPhoneRunIsCurrent?() != false
                    }
                }
            )
            toolHandler = nil
        } else {
            subscriptionBinding = nil
            toolHandler = handler
        }
        return RuntimeInvocation(request: request, generation: selectionGeneration, threadID: selectedThreadID, binding: binding, handler: toolHandler, subscription: subscriptionBinding)
    }

    private static func preflightDurableHistory(_ request: NativeRuntimeGenerateRequest) throws {
        if request.provider.kind.isSubscription {
            try preflightSubscriptionHistory(request)
            return
        }
        do { try NativeRuntimeWireCodec.preflight(request) }
        catch NativeRuntimeError.frameTooLarge {
            throw NativeChatRequestHistoryProjector.Failure.requestFrameTooLarge
        }
    }

    /// Only a live proof may widen the authenticated runtime envelope beyond
    /// the legacy request frame. Manual and fallback capacities remain useful
    /// for conservative planning, but cannot authorize a larger wire request.
    private static func expandedFrameAuthorization(
        for resolution: NativeChatContextBudgetPolicy.Resolution?,
        provider: NativeLocalModelProvider,
        apiKey: String?
    ) throws -> NativeRuntimeExpandedFrameAuthorization? {
        guard let resolution else { return nil }
        return try NativeRuntimeExpandedFrameAuthorization.liveProven(
            resolution: resolution,
            provider: provider,
            apiKey: apiKey)
    }

    private func requestHistory(excludingSidePrompt: UUID? = nil) -> [NativeChatHistoryMessage] {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = messages.filter { $0.id != excludingSidePrompt }
        let history: [NativeChatHistoryMessage]
        if let sideChatSeed {
            history = sideChatSeed + previous.map { .init(role: $0.role, content: $0.content) }
        } else {
            history = Self.boundedHistory(previous.filter { !$0.content.isEmpty }
                .map { .init(role: $0.role, content: $0.content) }, prompt: prompt)
        }
        guard let last = previous.last, last.id == standaloneTaskHandoff?.messageID,
              let note = standaloneTaskHandoff?.text else { return history }
        return Self.includingLocalTaskHandoff(in: history, publicReply: last.content, note: note,
            prompt: prompt, budget: .nativeDefault)
    }

    /// Character admission is distinct from actual authenticated frame admission.
    /// The resulting request still requires preflight before any execution write.
    static func boundedHistory(_ messages: [NativeChatHistoryMessage], prompt: String) -> [NativeChatHistoryMessage] {
        var result: [NativeChatHistoryMessage] = [], characters = prompt.utf16.count
        for message in messages.reversed() {
            guard result.count < NativeRuntimeProtocolV2.maximumHistoryMessages,
                  characters + message.content.utf16.count <= NativeRuntimeProtocolV2.maximumConversationCharacters else { break }
            result.append(message); characters += message.content.utf16.count
        }
        return result.reversed()
    }

    @ObservationIgnored private var standaloneTaskHandoff: (messageID: UUID, text: String)?

    private func append(_ message: NativeChatPaneMessage) {
        var nextMessages = messages
        nextMessages.append(message)
        if nextMessages.count > Self.maximumRetainedMessages {
            nextMessages.removeFirst(nextMessages.count - Self.maximumRetainedMessages)
        }
        setTranscript(
            messages: nextMessages,
            items: NativeChatTranscriptPresenter.volatileItems(messages: nextMessages)
        )
    }

    private func wasCancelled(_ error: Error, request: NativeRuntimeGenerateRequest) -> Bool {
        if Task.isCancelled || state == .cancelling(requestID: request.requestID) { return true }
        // A bare abort from a local model runtime carries no Stop intent.
        return request.provider.kind.isSubscription && Self.isRuntimeCancellation(error)
    }

    private static func isRuntimeCancellation(_ error: Error) -> Bool {
        error is CancellationError || error as? NativeRuntimeError == .cancelled
    }

    private static func missingResponseMessage(_ provider: NativeLocalProviderKind) -> String {
        provider.isSubscription ? "\(provider.displayName) ended without a response." :
            "The local model runtime ended without a response."
    }

    static func responseFailureMessage(_ error: Error, provider: NativeLocalProviderKind) -> String {
        if isRuntimeCancellation(error) {
            return ChatSavedFailurePresentation.stoppedBeforeFinishing
        }
        if provider.isSubscription {
            let name = provider.displayName
            if let runtime = error as? NativeRuntimeError {
                switch runtime {
                case .invalidRequest, .runtimeUnavailable, .launchFailed, .writeFailed:
                    return "Fusion could not start the \(name) request."
                case .malformedResponse, .unexpectedEvent:
                    return "Fusion could not read the \(name) response."
                case .foreignSession, .foreignResponse, .replayedResponse, .invalidResponseSequence:
                    return "Fusion could not match the \(name) response to this chat."
                case .runtimeFailure(let code, _, _) where code == "ended-without-response":
                    return missingResponseMessage(provider)
                default: break
                }
            }
            return (error as? LocalizedError)?.errorDescription ?? "The \(name) request failed."
        }
        return message(error)
    }

    private static func message(_ error: Error) -> String {
        if let runtimeError = error as? NativeRuntimeError {
            return switch runtimeError {
            case .invalidRequest:
                "Fusion could not start this local model request."
            default:
                runtimeError.errorDescription ?? "Fusion could not complete this request."
            }
        }
        return (error as? LocalizedError)?.errorDescription ?? "Fusion could not complete this request."
    }

    private static func messages(_ thread: NativeChatThreadRecord) -> [NativeChatPaneMessage] {
        let replaced = thread.replacedRetryPromptIDs
        return thread.messages.filter { !replaced.contains($0.id) }.map {
            .init(id: $0.id, role: $0.role == .user ? .user : .assistant, content: $0.content,
                fileAssistance: $0.fileAssistance, memoryCitation: $0.memoryCitation,
                reasoning: $0.reasoning, hostedPresentation: $0.hostedPresentation,
                localAttachments: $0.localAttachments)
        }
    }

    private func present(_ thread: NativeChatThreadRecord) {
        observeRetryReplacements(in: thread)
        setTranscript(
            messages: Self.messages(thread),
            items: Self.mergingTranscriptItems(
                earlier: archivedTranscriptItems,
                newer: NativeChatTranscriptPresenter.items(for: thread, includingReplacedAttempts: true)
            )
        )
        if let preview = stoppedPreviewOwner, preview.threadID == thread.id,
           preview.selectionGeneration == selectionGeneration,
           transcriptItems.contains(where: {
               switch $0 {
               case .unfinished(let id, _): id == .execution(preview.requestID)
               case .message(_, let details): details?.executionID == preview.requestID
               default: false
               }
           }) {
            streamingResponse = ""
        }
    }

    private func presentIfOwned(_ thread: NativeChatThreadRecord, owner: NativeChatRunOwner) {
        guard selectedThreadID == owner.threadID,
              selectionGeneration == owner.selectionGeneration,
              runOwner == owner else { return }
        present(thread)
    }

    private func observeRetryReplacements(in thread: NativeChatThreadRecord) {
        for message in thread.messages {
            if let predecessor = message.retryPredecessorID { retryLinks[message.id] = predecessor }
        }
    }

    private func clearTranscript() {
        retryLinks.removeAll()
        rawTranscriptItems.removeAll()
        sideChatFailedPrompt = nil
        sideChatFailedAttempt = nil
        sideChatAttemptsByPrompt.removeAll()
        sideChatFailedPicks = []
        sideChatSkillUses.removeAll()
        sideChatToolOutcomes.removeAll()
        setTranscript(messages: [], items: [])
    }

    private func setTranscript(
        messages: [NativeChatPaneMessage],
        items: [NativeChatTranscriptItem]
    ) {
        rawTranscriptItems = items
        let items = NativeChatAttemptProjection.items(from: items, links: retryLinks)
        if retryLinks.isEmpty { self.messages = messages }
        else {
            let visible = Set(items.compactMap { item -> UUID? in
                if case .message(let message, _) = item { return message.id }
                return nil
            })
            self.messages = messages.filter { visible.contains($0.id) }
        }
        if !answeringModelLabels.isEmpty {
            let ids = Set(messages.map(\.id))
            answeringModelLabels = answeringModelLabels.filter { ids.contains($0.key) }
        }
        guard items != transcriptItems else { return }
        memoryCitations = Dictionary(uniqueKeysWithValues: items.compactMap { item in
            guard case .message(let message, _) = item, let receipt = message.memoryCitation else { return nil }
            return (message.id, receipt)
        })
        transcriptItems = items
        if transcriptRevision < UInt64.max { transcriptRevision += 1 }
    }

    @discardableResult
    private func prependArchiveChunk(_ chunk: NativeChatThreadRecord) -> Bool {
        observeRetryReplacements(in: chunk)
        let pageItems = NativeChatTranscriptPresenter.items(for: chunk, allowsRetry: false, includingReplacedAttempts: true)
        let visibleIDs = Set(rawTranscriptItems.map(\.id))
        let newItems = pageItems.filter { !visibleIDs.contains($0.id) }
        guard !newItems.isEmpty else { return false }
        archivedTranscriptItems = Self.mergingTranscriptItems(
            earlier: newItems,
            newer: archivedTranscriptItems
        )
        setTranscript(
            messages: messages,
            items: Self.mergingTranscriptItems(
                earlier: archivedTranscriptItems,
                newer: rawTranscriptItems
            )
        )
        return true
    }

    private static func mergingTranscriptItems(
        earlier: [NativeChatTranscriptItem],
        newer: [NativeChatTranscriptItem]
    ) -> [NativeChatTranscriptItem] {
        var seen = Set<NativeChatTranscriptItem.ID>()
        var result: [NativeChatTranscriptItem] = []
        result.reserveCapacity(earlier.count + newer.count)
        for item in earlier + newer where seen.insert(item.id).inserted {
            result.append(item)
        }
        return result
    }

    private func isCurrentArchivePaging(
        _ owner: ArchivePagingOwner,
        pager: any NativeChatArchivePaging
    ) -> Bool {
        archivePagingRequestID == owner.requestID &&
            archivePager.map(ObjectIdentifier.init) == owner.pager &&
            ObjectIdentifier(pager) == owner.pager &&
            selectedThreadID == owner.threadID &&
            selectionGeneration == owner.selectionGeneration &&
            state != .closed
    }

    private func finishArchivePaging(_ owner: ArchivePagingOwner) {
        guard archivePagingRequestID == owner.requestID else { return }
        archivePagingRequestID = nil
        archivePagingTask = nil
        isLoadingEarlierArchiveHistory = false
    }

    @discardableResult
    private func cancelArchivePaging() -> Task<Void, Never>? {
        let pending = archivePagingTask
        archivePagingRequestID = nil
        pending?.cancel()
        archivePagingTask = nil
        isLoadingEarlierArchiveHistory = false
        return pending
    }

    private func resetArchivePaging() {
        cancelArchivePaging()
        archiveCursor = nil
        archiveTailIsResolved = false
        archivedTranscriptItems = []
        archiveHistoryErrorMessage = nil
        archiveHistoryRetryAvailable = true
        hasEarlierArchiveHistory = selectedThreadID.map {
            archivePager?.hasEarlierArchivedHistory(threadID: $0) == true
        } ?? false
    }

    private static func archivePagingFailure(_ error: Error) -> (message: String, canRetry: Bool) {
        if let service = error as? NativeChatLibraryServiceError {
            switch service {
            case .notReady, .shuttingDown:
                return (service.localizedDescription, true)
            default:
                return ("Archived history changed or is unavailable. Reopen Fusion to verify and reload it.", false)
            }
        }
        return ("Archived history is unavailable in this session. Reopen Fusion to verify and reload it.", false)
    }

    private struct ArchivePagingOwner {
        let requestID: UUID
        let pager: ObjectIdentifier
        let threadID: UUID
        let selectionGeneration: UInt64
    }

    private struct PendingInvalidation {
        let threadID: UUID?
        let task: Task<Void, Never>
    }
}
