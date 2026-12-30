#if DEBUG && !FUSION_RELEASE_BUILD
import CryptoKit
import Foundation
import FusionCore

/// Synthetic data for the two-app proof. An explicit workspace run can
/// persist this data in its private fixture directory for a restart check.
@MainActor final class NativeMacLinkedChatProofFixture {
    struct Start: Codable {
        let runID: String
        let threadID: UUID
        let projectID: String
        let chatID: String
        let prompt: String
        let namesChat: Bool
    }

    struct Decision: Codable {
        let runID: String
        let approvalID: UUID
        let allow: Bool
    }

    struct Finish: Codable {
        let runID: String
        let reason: NativeDeviceLinkBody.FinishReason
    }

    enum Failure: Error { case inactiveRun, pendingApproval, invalidHistory }

    let name: String
    let profileID: LocalProfileID
    let projectID: String
    let seededThreadID: UUID
    let modelID: String
    private(set) var starts: [Start] = []
    private(set) var stops: [String] = []
    private(set) var decisions: [Decision] = []
    private(set) var finishes: [Finish] = []
    var onChange: (() -> Void)?

    var threadIDs: [UUID] { records.keys.sorted { $0.uuidString < $1.uuidString } }
    var activeRunIDs: [String] {
        runs.values.filter { $0.begun && !$0.ended }.map { $0.request.id }.sorted()
    }

    private struct ChatKey: Codable, Hashable {
        let link: String
        let chat: String
    }

    private final class Run {
        let request: NativePhoneRunRequest
        let threadID: UUID
        let continuation: AsyncStream<NativePhoneRunEvent>.Continuation
        let isCurrent: @MainActor () -> Bool
        var begun = false
        var ended = false
        var approval: UUID?
        var approvalNumber = 0
        var reply = ""
        var replyTime: Int64?

        init(request: NativePhoneRunRequest, threadID: UUID,
             continuation: AsyncStream<NativePhoneRunEvent>.Continuation,
             isCurrent: @escaping @MainActor () -> Bool) {
            self.request = request
            self.threadID = threadID
            self.continuation = continuation
            self.isCurrent = isCurrent
        }
    }

    private struct WorkspaceHistory: Codable {
        let owner: LocalProfileID
        let clock: Int64
        let records: [UUID: NativeChatThreadRecord]
        let mappings: [ChatKey: UUID]
        let origins: [UUID: NativeLinkedPhoneOrigin]
        let starts: [Start]
        let stops: [String]
        let decisions: [Decision]
        let finishes: [Finish]
    }

    private var workspaceHistory: (any NativeDeviceLinkSecretStorage)?
    private var workspaceHistoryBytes: Data?
    var onStorageFailure: ((Error) -> Void)?

    private let project: NativeLinkedLibraryCatalog.ProjectSource
    private let lifecycle: UUID
    private var records: [UUID: NativeChatThreadRecord] = [:]
    private var mappings: [ChatKey: UUID] = [:]
    private var runs: [String: Run] = [:]
    private var origins: [UUID: NativeLinkedPhoneOrigin] = [:]
    private var clock: Int64 = 1_002

    init(name: String, profileID: LocalProfileID, projectName: String? = nil, longHistory: Bool = false) {
        precondition(!name.isEmpty && name.utf8.count <= 40 &&
                     !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
        self.name = name
        self.profileID = profileID
        let displayName = projectName ?? name
        let namespace = profileID.rawValue.uuidString.lowercased()
        let projectUUID = Self.id(namespace + ":project")
        projectID = projectUUID.uuidString.lowercased()
        seededThreadID = Self.id(namespace + ":seed")
        lifecycle = Self.id(namespace + ":history")
        modelID = Self.id(namespace + ":model").uuidString.lowercased()
        // This URL is an identity for catalog projection only. No folder is opened.
        let reference = NativeChatProjectReference.forFolder(
            URL(fileURLWithPath: "/synthetic-mac-chat-proof/" + namespace, isDirectory: true),
            displayName: displayName)!
        let date = Date(timeIntervalSince1970: 1)
        project = .init(grant: try! .init(id: ProjectGrantID(projectUUID), ownerID: profileID,
            revision: 1, mode: .readWrite, bookmark: Data([1]), displayName: displayName,
            allowsAgentReading: true, createdAt: date, updatedAt: date),
            reference: reference, lastUsedAtMilliseconds: nil)
        var earlier: [NativeChatMessageRecord] = []
        if longHistory {
            for turn in 1...32 {
                let time = Int64(2 * turn)
                let question = try! NativeChatMessageRecord(id: Self.id(namespace + ":earlier-question:\(turn)"),
                    role: .user, content: "Sample question \(turn)", createdAtMilliseconds: time)
                let answer = try! NativeChatMessageRecord(id: Self.id(namespace + ":earlier-answer:\(turn)"),
                    role: .assistant, content: "Sample answer \(turn)", createdAtMilliseconds: time + 1)
                earlier.append(question)
                earlier.append(answer)
            }
        }
        let messages = earlier + [
            try! NativeChatMessageRecord(id: Self.id(namespace + ":seed-question"), role: .user,
                content: "Saved question on " + name, createdAtMilliseconds: 1_000),
            try! NativeChatMessageRecord(id: Self.id(namespace + ":seed-answer"), role: .assistant,
                content: "Saved answer on " + name, createdAtMilliseconds: 1_001),
        ]
        records[seededThreadID] = try! .init(id: seededThreadID, revision: 1, title: name + " chat",
            titleIsUserDefined: true, createdAtMilliseconds: messages[0].createdAtMilliseconds,
            updatedAtMilliseconds: 1_001, messages: messages, project: reference)
    }

    func useWorkspaceHistory(_ storage: any NativeDeviceLinkSecretStorage) throws {
        let bytes = try storage.load()
        if let bytes {
            try StrictLocalJSONDocument.validate(bytes)
            let saved = try JSONDecoder().decode(WorkspaceHistory.self, from: bytes)
            guard saved.owner == profileID, saved.records[seededThreadID] != nil,
                  saved.records.allSatisfy({ $0.key == $0.value.id && $0.value.project == project.reference }),
                  saved.mappings.values.allSatisfy({ saved.records[$0] != nil }),
                  saved.clock > (saved.records.values.map(\.updatedAtMilliseconds).max() ?? 0) else {
                throw Failure.invalidHistory
            }
            clock = saved.clock
            records = saved.records
            mappings = saved.mappings
            origins = saved.origins
            starts = saved.starts
            stops = saved.stops
            decisions = saved.decisions
            finishes = saved.finishes
        }
        workspaceHistory = storage
        workspaceHistoryBytes = bytes
    }

    private func saveWorkspaceHistory() throws {
        guard let workspaceHistory else { return }
        let bytes = try JSONEncoder().encode(WorkspaceHistory(owner: profileID, clock: clock,
            records: records, mappings: mappings, origins: origins, starts: starts, stops: stops,
            decisions: decisions, finishes: finishes))
        try workspaceHistory.replace(bytes, expected: workspaceHistoryBytes)
        workspaceHistoryBytes = bytes
    }

    func projects() -> [NativeDeviceLinkHost.ProjectChoice] {
        [.init(id: projectID, name: project.grant.displayName, isAllowed: true)]
    }

    func models() -> NativeDeviceLinkHost.ModelCatalog {
        .init(models: [.init(id: modelID, name: "Proof model", provider: "fixture")], defaultModelID: modelID)
    }

    var library: NativeDeviceLinkHost.Library {
        .init(isReady: { true }, load: { [weak self] shared in
            guard let self else { return nil }
            return self.sources(shared: shared)
        }, historyVersion: { [weak self] thread in
            guard let self, let record = self.records[thread] else { return nil }
            return .init(lifecycle: self.lifecycle, revision: record.revision)
        }, readHistory: { [weak self] thread, version, before in
            guard let self, let record = self.records[thread], before == nil,
                  version == .init(lifecycle: self.lifecycle, revision: record.revision) else {
                throw Failure.invalidHistory
            }
            return .init(chunk: record, earlier: nil, hasNewerMessages: false, phoneOrigins: self.origins)
        })
    }

    func transcript(threadID: UUID) -> [NativeChatMessageRecord] { records[threadID]?.messages ?? [] }

    func start(_ request: NativePhoneRunRequest,
               isCurrent: @escaping @MainActor () -> Bool) async throws -> NativePhoneRunHandle {
        guard isCurrent() else { throw NativePhoneRunAdmissionError(.deviceOff) }
        guard request.projectID == projectID else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
        guard request.modelID == nil || request.modelID == modelID else {
            throw NativePhoneRunAdmissionError(.modelUnavailable)
        }
        guard NativeDeviceLinkWire.isUUIDv4(request.id), !request.linkID.isEmpty else {
            throw NativePhoneRunAdmissionError(.chatUnavailable)
        }
        try NativeDeviceLinkWire.requireID(request.chatID)
        guard runs[request.id] == nil else { throw NativePhoneRunAdmissionError(.runBusy) }
        let key = ChatKey(link: request.linkID, chat: request.chatID)
        let thread: UUID
        if let selected = request.threadID ?? request.legacyThreadID {
            guard let record = records[selected], record.project == project.reference,
                  request.threadID == nil || request.legacyThreadID == nil || request.threadID == request.legacyThreadID,
                  request.namesChat || mappings[key] == nil || mappings[key] == selected else {
                throw NativePhoneRunAdmissionError(.chatUnavailable)
            }
            thread = selected
        } else {
            guard !request.namesChat else { throw NativePhoneRunAdmissionError(.chatUnavailable) }
            thread = mappings[key] ?? Self.id(profileID.rawValue.uuidString + ":chat:" + key.link + ":" + key.chat)
            guard thread != seededThreadID else { throw NativePhoneRunAdmissionError(.chatUnavailable) }
        }
        guard !runs.values.contains(where: { $0.threadID == thread && !$0.ended }) else {
            throw NativePhoneRunAdmissionError(.runBusy)
        }
        // Validate the prompt before reserving the fixture run; only begin commits it.
        _ = try NativeChatMessageRecord(role: .user, content: request.prompt)
        let (events, continuation) = AsyncStream.makeStream(of: NativePhoneRunEvent.self)
        let run = Run(request: request, threadID: thread, continuation: continuation, isCurrent: isCurrent)
        runs[request.id] = run
        return .init(threadID: thread, events: events, decide: { [weak self] id, allow in
            self?.decide(runID: request.id, approvalID: id, allow: allow)
        }, stop: { [weak self] in
            self?.stop(runID: request.id)
        }, begin: { [weak self] in
            guard let self else { throw NativePhoneRunAdmissionError(.deviceOff) }
            try self.begin(run)
        }, modelName: "Proof model")
    }

    func emit(_ text: String, runID: String) throws {
        let run = try active(runID)
        let record = records[run.threadID]!
        let id = Self.id(runID + ":assistant")
        let time = run.replyTime ?? nextTime()
        let reply = run.reply + text
        let message = try NativeChatMessageRecord(id: id, role: .assistant, content: reply, createdAtMilliseconds: time)
        var messages = record.messages.filter { $0.id != id }
        messages.append(message)
        try save(thread: run.threadID, messages: messages)
        run.reply = reply
        run.replyTime = time
        recordOrigin(message: id, run: run)
        try saveWorkspaceHistory()
        run.continuation.yield(.reply(text))
        onChange?()
    }

    @discardableResult
    func requestApproval(runID: String, summary: String = "Review fixture action") throws -> UUID {
        let run = try active(runID)
        guard run.approval == nil else { throw Failure.pendingApproval }
        try NativeDeviceLinkWire.requireText(summary, limit: 4_096)
        run.approvalNumber += 1
        let id = Self.id(runID + ":approval:\(run.approvalNumber)")
        run.approval = id
        run.continuation.yield(.approval(id, summary))
        onChange?()
        return id
    }

    func finish(runID: String, reason: NativeDeviceLinkBody.FinishReason = .complete) throws {
        let run = try active(runID)
        run.ended = true
        run.approval = nil
        finishes.append(.init(runID: runID, reason: reason))
        try saveWorkspaceHistory()
        run.continuation.yield(.finished(reason))
        run.continuation.finish()
        onChange?()
    }

    private func begin(_ run: Run) throws {
        guard run.isCurrent(), !run.ended else { throw NativePhoneRunAdmissionError(.deviceOff) }
        guard !run.begun else { throw NativePhoneRunAdmissionError(.runBusy) }
        let id = Self.id(run.request.id + ":user")
        let message = try NativeChatMessageRecord(id: id, role: .user, content: run.request.prompt,
                                                  createdAtMilliseconds: nextTime())
        try save(thread: run.threadID, messages: (records[run.threadID]?.messages ?? []) + [message])
        mappings[.init(link: run.request.linkID, chat: run.request.chatID)] = run.threadID
        run.begun = true
        starts.append(.init(runID: run.request.id, threadID: run.threadID, projectID: projectID,
                            chatID: run.request.chatID, prompt: run.request.prompt, namesChat: run.request.namesChat))
        recordOrigin(message: id, run: run)
        try saveWorkspaceHistory()
        onChange?()
    }

    func decideFromHost(runID: String, approvalID: UUID, allow: Bool) throws {
        let run = try active(runID)
        guard run.approval == approvalID else { throw Failure.pendingApproval }
        decide(runID: runID, approvalID: approvalID, allow: allow)
    }

    private func decide(runID: String, approvalID: UUID, allow: Bool) {
        guard let run = try? active(runID), run.approval == approvalID else { return }
        run.approval = nil
        decisions.append(.init(runID: runID, approvalID: approvalID, allow: allow))
        do { try saveWorkspaceHistory() }
        catch { onStorageFailure?(error); return }
        run.continuation.yield(.approvalEnded(approvalID, allow))
        onChange?()
    }

    private func stop(runID: String) {
        guard let run = runs[runID], !run.ended else { return }
        run.ended = true
        run.approval = nil
        if run.begun {
            stops.append(runID)
            finishes.append(.init(runID: runID, reason: .stopped))
        }
        do { try saveWorkspaceHistory() }
        catch { onStorageFailure?(error) }
        run.continuation.finish()
        onChange?()
    }

    private func active(_ id: String) throws -> Run {
        guard let run = runs[id], run.begun, !run.ended, run.isCurrent() else { throw Failure.inactiveRun }
        return run
    }

    private func save(thread: UUID, messages: [NativeChatMessageRecord]) throws {
        let old = records[thread]
        records[thread] = try .init(id: thread, revision: (old?.revision ?? 0) + 1,
            title: old?.title ?? NativeChatThreadRecord.derivedTitle(from: messages[0].content),
            titleIsUserDefined: old?.titleIsUserDefined ?? false,
            createdAtMilliseconds: old?.createdAtMilliseconds ?? messages.first!.createdAtMilliseconds,
            updatedAtMilliseconds: nextTime(), messages: messages, project: project.reference)
    }

    private func recordOrigin(message: UUID, run: Run) {
        if let scope = run.request.historyOriginScope {
            origins[message] = .init(scope: scope, threadID: run.threadID, runID: run.request.id)
        }
    }

    private func sources(shared: Set<String>) -> NativeLinkedLibraryCatalog.Sources {
        let visible = shared.contains(projectID)
        let heads: [NativeChatFolderMetadata] = visible ? records.values.map { record -> NativeChatFolderMetadata in
            var head = NativeChatFolderMetadata(ownerID: profileID, thread: record)
            head.madeElsewhere = false
            head.messageCount = record.messages.count
            return head
        } : []
        var activity: [UUID: NativeLinkedLibraryCatalog.Activity] = [:]
        for run in runs.values where run.begun && !run.ended {
            activity[run.threadID] = run.approval == nil ? .running : .needsApproval
        }
        return .init(profile: profileID, projects: visible ? [project] : [],
                     chatHeads: heads, activityByThreadID: activity)
    }

    private func nextTime() -> Int64 { defer { clock += 1 }; return clock }

    private static func id(_ seed: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x40
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }
        return UUID(uuidString: [hex[0..<4], hex[4..<6], hex[6..<8], hex[8..<10], hex[10..<16]]
            .map { $0.joined() }.joined(separator: "-"))!
    }
}
#endif
