import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class Native74VBranchAccessTests: XCTestCase {
    func testProvenUnsentRetryRetainsFullAccessAndUsesTheCurrentLocalRouteInTheSameChat() async throws {
        let failed = AutomaticMemoryRunProbe(events: [], holdEvents: true)
        let runtime = AutomaticMemoryRuntime(probes: [failed,
            AutomaticMemoryRunProbe(events: [.completed(text: "Synthetic same-chat reply", finishReason: "stop", usage: nil)])])
        var selected = NativeModelConfiguration(provider: .developerDefault)
        let h = try await Branch74VFixture.make(mode: .fullAccess, runtime: runtime, configuration: { selected })
        defer { h.dispose() }
        let chat = try XCTUnwrap(h.workspace.chatStore(for: h.paneID))
        try await h.settle { chat.folderThreadIsHydrated }
        chat.draft = "Retry with my existing project access"
        XCTAssertTrue(chat.send())
        await fulfillment(of: [failed.started], timeout: 3)
        failed.releaseFailure(NativeRuntimeError.runtimeFailure(code: "provider-connection-failed-before-request",
            message: "untrusted refusal detail"))
        await chat.drain().value
        try await h.settle { h.library.canStartRun(threadID: h.threadID) }
        let first = try XCTUnwrap(runtime.preparations.first?.request)
        let original = try XCTUnwrap(h.library.thread(id: h.threadID))
        selected = NativeModelConfiguration(provider: .init(kind: .custom, providerId: "synthetic-current-route",
            modelId: "synthetic-current-model", baseUrl: "http://127.0.0.1:1/v1"))

        h.workspace.retryFocusedChat()
        try await h.settle { runtime.prepareCount == 2 && !chat.isRunning }

        let retried = try XCTUnwrap(runtime.preparations.last?.request)
        XCTAssertEqual(chat.selectedThreadID, h.threadID)
        XCTAssertEqual(h.library.threads.count, 1)
        XCTAssertEqual(retried.provider, selected.provider)
        XCTAssertEqual(retried.workspace?.grantId, first.workspace?.grantId)
        XCTAssertEqual(retried.workspace?.allowsOutsidePaths, true)
        XCTAssertTrue(retried.workspace?.tools.contains("runCommand") == true)
        XCTAssertTrue(retried.workspace?.tools.contains("createFile") == true)
        XCTAssertEqual(h.workspace.chatApprovalMode(for: h.paneID), .fullAccess)
        XCTAssertNil(h.workspace.pendingFullAccessConfirmation)
        XCTAssertEqual(h.library.thread(id: h.threadID)?.executions.first, original.executions.first)
        XCTAssertEqual(h.library.thread(id: h.threadID)?.messages.last?.content, "Synthetic same-chat reply")
        _ = await h.workspace.finishNativeClose()?.value
    }

    func test74WZeroOutputFailureRetryReplacesVisibleTurnAndRetainsExactGrant() async throws {
        let failed = AutomaticMemoryRunProbe(events: [], holdEvents: true)
        let runtime = AutomaticMemoryRuntime(probes: [failed,
            AutomaticMemoryRunProbe(events: [.completed(text: "Synthetic same-chat reply", finishReason: "stop", usage: nil)])])
        var selected = NativeModelConfiguration(provider: .developerDefault)
        let h = try await Branch74VFixture.make(mode: .fullAccess, runtime: runtime, configuration: { selected })
        defer { h.dispose() }
        let chat = try XCTUnwrap(h.workspace.chatStore(for: h.paneID))
        try await h.settle { chat.folderThreadIsHydrated }
        chat.draft = "Retry with my existing project access"
        XCTAssertTrue(chat.send())
        await fulfillment(of: [failed.started], timeout: 3)
        let envelope = try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: Data(
            #"{"type":"failure","requestId":"fixture","code":"provider-unavailable","message":"private-body","httpStatus":503,"providerOutputObserved":false}"#.utf8))
        failed.releaseFailure(NativeRuntimeError.runtimeFailure(code: "provider-unavailable",
            message: "untrusted refusal detail", provider: envelope.providerFailure))
        await chat.drain().value
        try await h.settle { h.library.canStartRun(threadID: h.threadID) }
        let first = try XCTUnwrap(runtime.preparations.first?.request)
        let original = try XCTUnwrap(h.library.thread(id: h.threadID))
        selected = NativeModelConfiguration(provider: .init(kind: .custom, providerId: "synthetic-current-route",
            modelId: "synthetic-current-model", baseUrl: "http://127.0.0.1:1/v1"))

        h.workspace.retryFocusedChat()
        try await h.settle { runtime.prepareCount == 2 && !chat.isRunning }

        let retried = try XCTUnwrap(runtime.preparations.last?.request)
        XCTAssertEqual(chat.selectedThreadID, h.threadID)
        XCTAssertEqual(h.library.threads.count, 1)
        XCTAssertEqual(retried.provider, selected.provider)
        XCTAssertEqual(retried.workspace?.grantId, first.workspace?.grantId)
        XCTAssertEqual(retried.workspace?.allowsOutsidePaths, true)
        XCTAssertTrue(retried.workspace?.tools.contains("runCommand") == true)
        XCTAssertTrue(retried.workspace?.tools.contains("createFile") == true)
        XCTAssertEqual(h.workspace.chatApprovalMode(for: h.paneID), .fullAccess)
        XCTAssertNil(h.workspace.pendingFullAccessConfirmation)
        XCTAssertEqual(h.library.thread(id: h.threadID)?.executions.first, original.executions.first)
        XCTAssertEqual(h.library.thread(id: h.threadID)?.messages.last?.content, "Synthetic same-chat reply")
        XCTAssertEqual(chat.messages.filter { $0.role == .user && $0.content == first.prompt }.count, 1)
        XCTAssertEqual(retried.history.filter { $0.role == .user && $0.content == first.prompt }.count, 0)
        XCTAssertEqual(h.library.thread(id: h.threadID)?.executions.count, 2, "Keep both audit attempts")
        _ = await h.workspace.finishNativeClose()?.value
    }

    func testReasoningAndPartialAnswerRetryStayInChatWithPreviousAttempt() async throws {
        for reasoning in [false, true] {
            let failed = AutomaticMemoryRunProbe(events: [], holdEvents: true)
            let runtime = AutomaticMemoryRuntime(probes: [failed,
                AutomaticMemoryRunProbe(events: [.completed(text: "Retried reply", finishReason: "stop", usage: nil)])])
            let h = try await Branch74VFixture.make(mode: .askForApproval, runtime: runtime)
            defer { h.dispose() }
            let chat = try XCTUnwrap(h.workspace.chatStore(for: h.paneID))
            try await h.settle { chat.folderThreadIsHydrated }
            chat.draft = "Synthetic partial response"
            XCTAssertTrue(chat.send())
            await fulfillment(of: [failed.started], timeout: 3)
            failed.emit(reasoning ? .reasoningDelta("Thinking") : .delta("Partial"))
            try await h.settle { reasoning ? !chat.streamingReasoning.isEmpty : !chat.streamingResponse.isEmpty }
            let details = try NativeProviderFailureDetails(httpStatus: 503, providerCode: nil, providerOutputObserved: true)
            failed.releaseFailure(NativeRuntimeError.runtimeFailure(code: "provider-unavailable", message: "private", provider: details))
            await chat.drain().value
            try await h.settle { h.library.canStartRun(threadID: h.threadID) }
            let original = try XCTUnwrap(h.library.thread(id: h.threadID))
            let first = try XCTUnwrap(runtime.preparations.first?.request)
            h.workspace.retryFocusedChat()
            try await h.settle { runtime.prepareCount == 2 && !chat.isRunning }
            let retried = try XCTUnwrap(runtime.preparations.last?.request)
            XCTAssertEqual(chat.selectedThreadID, h.threadID)
            XCTAssertEqual(h.library.threads.count, 1)
            XCTAssertEqual(h.library.thread(id: h.threadID)?.executions.first, original.executions.first)
            XCTAssertEqual(h.library.thread(id: h.threadID)?.executions.count, 2)
            XCTAssertEqual(retried.workspace?.grantId, first.workspace?.grantId)
            try await h.settle {
                chat.transcriptItems.contains { item in
                    if case .previousAttempts(_, let attempts) = item {
                        return attempts.contains { attempt in
                            reasoning ? attempt.reasoning?.contains("Thinking") == true : attempt.text?.contains("Partial") == true
                        }
                    }
                    return false
                }
            }
            _ = await h.workspace.finishNativeClose()?.value
        }
    }

    func testMessageBranchInheritsAskModeAndIndependentEditCommandScope() async throws {
        let h = try await Branch74VFixture.make(mode: .askForApproval)
        defer { h.dispose() }
        let parentBinding = try h.binding()

        let childID = try await h.branch()
        let childKey = NativeChatModelSelectionKey(ownerID: h.library.ownerID, threadID: childID)
        let childAccess = h.workspace.agentAccess(for: h.paneID)
        let childBinding = try h.binding()

        XCTAssertEqual(h.workspace.chatApprovalMode(for: h.paneID), .askForApproval)
        XCTAssertEqual(h.workspace.chatApprovalPreferences.selection(for: childKey), .askForApproval)
        XCTAssertTrue(childAccess.allowsEditing, "Branch must retain the parent's scoped editing grant")
        XCTAssertTrue(childAccess.allowsCommands, "Branch must retain the parent's scoped command grant")
        XCTAssertTrue(childBinding.configuration.tools.contains("createFile"))
        XCTAssertTrue(childBinding.configuration.tools.contains("runCommand"))
        XCTAssertNotEqual(childBinding.configuration.grantId, parentBinding.configuration.grantId,
                          "Parent and child must own independent hosts")
        XCTAssertFalse(h.workspace.chatApprovalPreferences.hasConfirmedFullAccess(for: childKey))
        _ = await h.workspace.finishNativeClose()?.value
    }

    func testBranchScopesRunRealProjectEditsAndCommandsUnderTheInheritedReviewMode() async throws {
        for mode in [NativeAgentApprovalMode.askForApproval, .approveForMe] {
            let h = try await Branch74VFixture.make(mode: mode)
            defer { h.dispose() }
            _ = try await h.branch()
            let binding = try h.binding()
            let edited = await h.call(binding, "createFile", .init(path: "child.txt", text: "child scope"), approve: true)
            XCTAssertTrue(edited.success, edited.output)
            XCTAssertEqual(try? String(contentsOf: h.project.appendingPathComponent("child.txt"), encoding: .utf8), "child scope")
            XCTAssertEqual(h.workspace.chatApprovalMode(for: h.paneID), mode)
            XCTAssertEqual(h.reviewCount, mode == .askForApproval ? 1 : 0,
                           "Ask reviews project edits and Approve for me permits this ordinary edit")
            let command = await h.call(binding, "runCommand", .init(path: ".", command: "printf branch-scope"), approve: true)
            XCTAssertTrue(command.success, command.output)
            if command.success {
                let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(command.output.utf8)) as? [String: Any])
                XCTAssertEqual(receipt["output"] as? String, "branch-scope")
                XCTAssertEqual(receipt["exitCode"] as? Int, 0)
            }
            _ = await h.workspace.finishNativeClose()?.value
        }
    }

    func testFullParentBranchStaysScopedUntilTheChildExplicitlyConfirmsFullAccess() async throws {
        let h = try await Branch74VFixture.make(mode: .fullAccess)
        defer { h.dispose() }
        let childID = try await h.branch()
        let key = NativeChatModelSelectionKey(ownerID: h.library.ownerID, threadID: childID)
        let access = h.workspace.agentAccess(for: h.paneID)
        XCTAssertEqual(h.workspace.chatApprovalMode(for: h.paneID), .approveForMe)
        XCTAssertEqual(access.approvalMode, .approveForMe)
        XCTAssertTrue(access.allowsEditing)
        XCTAssertTrue(access.allowsCommands)
        XCTAssertNotEqual(try h.binding().configuration.allowsOutsidePaths, true)
        XCTAssertFalse(h.workspace.chatApprovalPreferences.hasConfirmedFullAccess(for: key))
        let chat = try XCTUnwrap(h.workspace.chatStore(for: h.paneID))
        h.workspace.chooseChatApprovalMode(.fullAccess, paneID: h.paneID, threadID: childID,
            selectionGeneration: chat.selectionGeneration)
        XCTAssertNotNil(h.workspace.pendingFullAccessConfirmation)
        h.workspace.cancelFullAccessConfirmation()
        XCTAssertEqual(h.workspace.chatApprovalMode(for: h.paneID), .approveForMe)
        XCTAssertFalse(h.workspace.chatApprovalPreferences.hasConfirmedFullAccess(for: key))
        h.workspace.chooseChatApprovalMode(.fullAccess, paneID: h.paneID, threadID: childID,
            selectionGeneration: chat.selectionGeneration)
        h.workspace.confirmFullAccess(try XCTUnwrap(h.workspace.pendingFullAccessConfirmation))
        h.workspace.fullAccessWarningDidDismiss(paneID: h.paneID)
        XCTAssertEqual(h.workspace.chatApprovalMode(for: h.paneID), .fullAccess)
        XCTAssertTrue(h.workspace.chatApprovalPreferences.hasConfirmedFullAccess(for: key))
        _ = await h.workspace.finishNativeClose()?.value
    }

    func testBranchPreservesTheParentsForcedSessionReviewForRealEdits() async throws {
        let h = try await Branch74VFixture.make(mode: .approveForMe)
        defer { h.dispose() }
        let parent = h.workspace.agentAccess(for: h.paneID)
        parent.requireApprovalForSession()
        _ = try await h.branch()
        let child = h.workspace.agentAccess(for: h.paneID)
        XCTAssertTrue(parent.requiresApprovalForSession)
        XCTAssertTrue(child.requiresApprovalForSession)
        XCTAssertEqual(h.workspace.chatApprovalMode(for: h.paneID), .askForApproval)
        let binding = try h.binding()
        let accepted = await h.call(binding, "createFile", .init(path: "reviewed.txt", text: "approved child edit"), approve: true)
        XCTAssertTrue(accepted.success, accepted.output)
        XCTAssertEqual(h.reviewCount, 1)
        XCTAssertEqual(try String(contentsOf: h.project.appendingPathComponent("reviewed.txt"), encoding: .utf8), "approved child edit")
        let declined = await h.call(binding, "createFile", .init(path: "declined.txt", text: "must not exist"), approve: false)
        XCTAssertFalse(declined.success)
        XCTAssertEqual(h.reviewCount, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.project.appendingPathComponent("declined.txt").path))
        _ = await h.workspace.finishNativeClose()?.value
    }

    func testEditOnlyParentNeverAddsCommandScopeToItsBranch() async throws {
        let h = try await Branch74VFixture.make(mode: .approveForMe, allowCommands: false)
        defer { h.dispose() }
        _ = try await h.branch()
        let binding = try h.binding()
        XCTAssertTrue(binding.configuration.tools.contains("createFile"))
        XCTAssertFalse(binding.configuration.tools.contains("runCommand"))
        XCTAssertEqual(h.workspace.chatApprovalMode(for: h.paneID), .approveForMe)
        _ = await h.workspace.finishNativeClose()?.value
    }

    func testMovedAndReplacedRootsCannotReceiveInheritedMutationScopes() async throws {
        for replace in [false, true] {
            let h = try await Branch74VFixture.make(mode: .approveForMe)
            defer { h.dispose() }
            _ = try await h.branch(afterAdmission: {
                try FileManager.default.moveItem(at: h.project, to: h.root.appendingPathComponent("moved-project"))
                if replace { try FileManager.default.createDirectory(at: h.project, withIntermediateDirectories: false) }
            })
            XCTAssertFalse(h.workspace.agentAccess(for: h.paneID).allowsEditing)
            XCTAssertFalse(h.workspace.agentAccess(for: h.paneID).allowsCommands)
            _ = await h.workspace.finishNativeClose()?.value
        }
    }

    func testSourceRevocationAndModeChangesDuringBranchCommitDoNotTransferAuthority() async throws {
        for changeMode in [false, true] {
            let h = try await Branch74VFixture.make(mode: .approveForMe)
            defer { h.dispose() }
            let source = h.workspace.agentAccess(for: h.paneID)
            _ = try await h.branch(afterAdmission: {
                if changeMode { source.selectChatApprovalMode(.askForApproval) }
                else { source.disconnect() }
            })
            XCTAssertFalse(h.workspace.agentAccess(for: h.paneID).allowsEditing)
            XCTAssertFalse(h.workspace.agentAccess(for: h.paneID).allowsCommands)
            _ = await h.workspace.finishNativeClose()?.value
        }
    }

    func testSharedProjectRevocationDuringCommitCannotTransferScopes() async throws {
        let h = try await Branch74VFixture.make(mode: .approveForMe)
        defer { h.dispose() }
        let liveness = try XCTUnwrap(h.owner.selection?.agentLiveness)
        _ = try await h.branch(afterAdmission: { liveness.invalidateAndWait() })
        XCTAssertFalse(h.workspace.agentAccess(for: h.paneID).allowsEditing)
        XCTAssertFalse(h.workspace.agentAccess(for: h.paneID).allowsCommands)
        _ = await h.workspace.finishNativeClose()?.value
    }

    func testCancelledOrChangedOwnerHandoffCannotRegrantAChildScope() async throws {
        for changeOwner in [false, true] {
            let h = try await Branch74VFixture.make(mode: .approveForMe)
            defer { h.dispose() }
            let handoff = h.workspace.prepareBranchProjectAccess(paneID: h.paneID)
            let childID = try await h.branch()
            let child = h.workspace.agentAccess(for: h.paneID)
            child.disconnect()
            if changeOwner {
                let budget = ProjectResourceBudget()
                h.workspace.projects = ProjectWindowStore(access: ProjectAccessService(
                    storage: ProjectGrantStorage(rootURL: h.root.appendingPathComponent("other-owner"), budget: budget),
                    budget: budget, profileID: LocalProfileID()),
                    reader: RecoveryReaderStub(label: "other-74v", gates: RecoveryTestGates()), budget: budget)
            }
            let transfer = Task { await handoff(childID) }
            if !changeOwner { transfer.cancel() }
            await transfer.value
            XCTAssertFalse(child.allowsEditing)
            XCTAssertFalse(child.allowsCommands)
            _ = await h.workspace.finishNativeClose()?.value
        }
    }

    func testAutomaticRetryAndEditPrepareTheFirstRequestWithScopedChildTools() async throws {
        for edit in [false, true] {
            let runtime = AutomaticMemoryRuntime { _ in
                AutomaticMemoryRunProbe(events: [.completed(text: "Synthetic branch reply", finishReason: "stop", usage: nil)])
            }
            let h = try await Branch74VFixture.make(mode: .fullAccess, runtime: runtime)
            defer { h.dispose() }
            let chat = try XCTUnwrap(h.workspace.chatStore(for: h.paneID))
            try await h.settle { chat.folderThreadIsHydrated }
            let confirmation = try XCTUnwrap(edit
                ? chat.makeEditConfirmation(messageID: try XCTUnwrap(chat.messages.first(where: { $0.role == .user })?.id))
                : chat.makeRetryConfirmation())
            XCTAssertTrue(chat.confirmBranch(confirmation, editedPrompt: edit ? "Edited synthetic prompt" : nil),
                chat.errorMessage ?? "Branch admission failed")
            try await h.settle { runtime.prepareCount == 1 && !chat.isRunning }
            let prepared = try XCTUnwrap(runtime.preparations.first)
            XCTAssertTrue(prepared.hadWorkspaceBinding)
            XCTAssertTrue(prepared.request.workspace?.tools.contains("createFile") == true)
            XCTAssertTrue(prepared.request.workspace?.tools.contains("runCommand") == true)
            XCTAssertNotEqual(prepared.request.workspace?.allowsOutsidePaths, true)
            XCTAssertEqual(h.workspace.chatApprovalMode(for: h.paneID), .approveForMe)
            let childID = try XCTUnwrap(chat.selectedThreadID)
            XCTAssertNotEqual(childID, h.threadID)
            XCTAssertFalse(h.workspace.chatApprovalPreferences.hasConfirmedFullAccess(for:
                .init(ownerID: h.library.ownerID, threadID: childID)))
            _ = await h.workspace.finishNativeClose()?.value
        }
    }
}

@MainActor
private final class Branch74VFixture {
    let root: URL
    let project: URL
    let workspace: WorkspaceStore
    let library: NativeChatLibraryService
    let owner: ProjectWindowStore
    let threadID: UUID
    let messageID: UUID
    var reviewCount = 0
    var paneID: UUID { workspace.layout.focusedPaneID }

    init(root: URL, project: URL, workspace: WorkspaceStore, library: NativeChatLibraryService,
         owner: ProjectWindowStore, threadID: UUID, messageID: UUID) {
        self.root = root; self.project = project; self.workspace = workspace; self.library = library
        self.owner = owner; self.threadID = threadID; self.messageID = messageID
    }

    static func make(mode: NativeAgentApprovalMode, allowCommands: Bool = true,
                     runtime: AutomaticMemoryRuntime? = nil,
                     configuration: (@MainActor () throws -> NativeModelConfiguration)? = nil) async throws -> Branch74VFixture {
        let root = FusionTestHomeVolume.baseDirectory
            .appendingPathComponent("Fusion74VBranch-" + UUID().uuidString, isDirectory: true)
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let ownerID = LocalProfileID(), threadID = UUID()
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(project, displayName: "project"))
        let message = try NativeChatMessageRecord(role: .assistant, content: "Synthetic branch source",
            createdAt: Date(timeIntervalSince1970: 2))
        let user = try NativeChatMessageRecord(role: .user, content: "Synthetic prompt",
            createdAt: Date(timeIntervalSince1970: 1))
        let storage = NativeChatFolderStore(rootURL: root, ownerID: ownerID)
        _ = try await storage.create(metadata: .init(ownerID: ownerID, id: threadID,
            title: "Branch source", createdAtMilliseconds: 1_000, project: reference),
            initialRecords: [.init(messages: [user, message], updatedAtMilliseconds: 2_000)])
        let library = NativeChatLibraryService(ownerID: ownerID, profile: ChatCleanupTestProfile(ownerID),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: ownerID))
        await library.load()
        try await library.hydrateFolderThread(threadID)
        let workspace: WorkspaceStore
        if let runtime { workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatConfiguration: configuration) }
        else { workspace = WorkspaceStore(chatConfiguration: configuration) }
        workspace.nativeCompositionIsClear = { true }; workspace.nativeCloseIsProtected = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: threadID)
        let budget = ProjectResourceBudget()
        let owner = ProjectWindowStore(access: ProjectAccessService(
            storage: ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget),
            budget: budget, profileID: ownerID),
            reader: RecoveryReaderStub(label: "74v", gates: RecoveryTestGates()), budget: budget)
        workspace.projects = owner
        let request = try XCTUnwrap(owner.chooseFolder())
        owner.pickerCompleted(.success([project]), request: request)
        owner.confirmConsent()
        await owner.waitForOpening()
        let h = Branch74VFixture(root: root, project: project, workspace: workspace, library: library,
            owner: owner, threadID: threadID, messageID: message.id)
        workspace.configureAgentLeases(mutation: { _, _ in NativeAgentEditorMutationLease {} },
            command: { _ in NativeAgentEditorMutationLease {} })
        let configure = workspace.chatAccess.configure
        workspace.chatAccess.configure = { access in
            configure(access)
            access.checkpointStore = nil
            access.folderChoiceOverride = { done in done(nil) }
        }
        for access in workspace.chatAccess.all { workspace.chatAccess.configure(access) }
        try await h.settle { workspace.focusedChatThreadID == threadID && owner.selection != nil &&
            !workspace.chatAccess.all.contains(where: \.isPreparingProjectAccess) }
        let selected = try XCTUnwrap(owner.selection)
        let key = NativeChatModelSelectionKey(ownerID: ownerID, threadID: threadID)
        if mode == .fullAccess { workspace.chatApprovalPreferences.confirmFullAccess(for: key) }
        else { workspace.chatApprovalPreferences.select(mode, for: key) }
        let access = workspace.chatAccess.session(for: key)
        access.selectChatApprovalMode(mode)
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true)
        let commands = allowCommands ? try NativeAgentCommandHost(rootURL: project, grantID: host.grantID) : nil
        await access.replaceHost(host, selection: selected, commands: commands)
        XCTAssertEqual(access.allowsCommands, allowCommands)
        return h
    }

    func branch(afterAdmission: () throws -> Void = {}) async throws -> UUID {
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        XCTAssertTrue(workspace.canBranchFromMessage(paneID: paneID))
        workspace.branchFromMessage(paneID: paneID, threadID: threadID,
            selectionGeneration: chat.selectionGeneration, messageID: messageID)
        try afterAdmission()
        try await settle { self.library.threads.count == 2 && chat.selectedThreadID != self.threadID &&
            !self.workspace.chatAccess.all.contains(where: \.isPreparingProjectAccess) }
        return try XCTUnwrap(chat.selectedThreadID)
    }

    func binding() throws -> NativeWorkspaceRunBinding {
        try XCTUnwrap(workspace.agentAccess(for: paneID).binding(selection: owner.selection, isCurrent: { true }))
    }

    func call(_ binding: NativeWorkspaceRunBinding, _ tool: String,
              _ arguments: NativeWorkspaceToolArguments, approve: Bool) async -> NativeWorkspaceToolResult {
        var result: NativeWorkspaceToolResult?
        let task = Task { result = await binding.handler(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: tool, arguments: arguments), .unmanaged) }
        for _ in 0..<500 {
            if result != nil { break }
            for access in workspace.chatAccess.all where access.pendingReview != nil || access.pendingCommandReview != nil {
                reviewCount += 1
                access.resolveReview(approved: approve)
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        for access in workspace.chatAccess.all { access.resolveReview(approved: false) }
        await task.value
        return result ?? .init(success: false, output: "Synthetic tool call did not settle")
    }

    func settle(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Synthetic branch fixture did not settle")
        throw NativeRuntimeError.timedOut
    }

    func dispose() { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
}
