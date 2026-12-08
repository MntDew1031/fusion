import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatWorkspaceCancellationTests: XCTestCase {
    func test75CWorkspaceChatsContinueThroughSwitchNewChatAndSettingsWithExactStop() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Background75C-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("75C project read".utf8).write(to: root.appendingPathComponent("sample.txt"))
        defer { _ = try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let profile = WorkspaceCancellationProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let project = try XCTUnwrap(NativeChatProjectReference.forFolder(root, displayName: root.lastPathComponent))
        let first = try await library.createThread(project: project)
        let second = try await library.createThread(project: project)
        let runtime = WorkspaceCancellationRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: first.id)
        let gates = RecoveryTestGates()
        let projects = ProjectWindowStore(access: WorkspaceCancellationMetadataAccess(gates: gates, profileID: profile.owner),
            reader: RecoveryReaderStub(label: "background-75c", gates: gates), budget: ProjectResourceBudget())
        workspace.projects = projects
        let picker = try XCTUnwrap(projects.chooseFolder())
        projects.pickerCompleted(.success([root]), request: picker)
        projects.confirmConsent()
        await projects.waitForOpening()
        try await eventually { workspace.selectedChatProject == project && workspace.agentAccess.isEnabled(for: projects.selection) }
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.selectChat(threadID: first.id)
        let firstPane = try XCTUnwrap(workspace.chatStore(for: paneID))
        firstPane.draft = "Same title prompt"
        XCTAssertTrue(firstPane.send())
        let firstRequest = try await runtime.nextRequest()
        XCTAssertNotNil(firstRequest.workspace)
        workspace.selectChat(threadID: second.id)
        try await eventually { workspace.hasChatProjectReadAccess(paneID: paneID) }
        let secondPane = try XCTUnwrap(workspace.chatStore(for: paneID))
        secondPane.draft = "Same title prompt"
        XCTAssertTrue(secondPane.send())
        let secondRequest = try await runtime.nextRequest(after: firstRequest.requestID)
        XCTAssertNotNil(secondRequest.workspace)
        XCTAssertTrue(firstPane.isRunning, "Switching chats must preserve its producer")
        XCTAssertTrue(secondPane.isRunning)
        XCTAssertEqual(library.thread(id: first.id)?.executions.last?.status, .running)
        XCTAssertEqual(library.thread(id: second.id)?.executions.last?.status, .running)
        XCTAssertEqual(library.thread(id: first.id)?.title, library.thread(id: second.id)?.title)
        XCTAssertNotEqual(first.id, second.id, "Equal sidebar titles are distinct durable chats")

        workspace.createChat()
        try await eventually { workspace.chatStore(for: paneID)?.selectedThreadID != second.id }
        XCTAssertEqual(library.threads.count, 3)
        let settingsRouter = NativeSettingsWorkspaceRouter()
        settingsRouter.requestSettingsTab(.models)
        XCTAssertEqual(settingsRouter.consumeSettingsTab(), .models)
        workspace.select(.memory)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(firstPane.isRunning)
        XCTAssertTrue(secondPane.isRunning)
        let cancellations = await runtime.cancelledIDs()
        XCTAssertEqual(cancellations, [])
        for request in [firstRequest, secondRequest] {
            let result = try await runtime.readProject(requestID: request.requestID)
            XCTAssertTrue(result.success, "The exact original workspace grant remains live")
            XCTAssertEqual(result.output.contains("75C project read"), true)
        }
        workspace.selectChat(threadID: first.id)
        let rejoined = try XCTUnwrap(workspace.chatStore(for: paneID))
        XCTAssertTrue(rejoined.isRunning)
        workspace.stopFocusedChat()
        try await eventually { await runtime.cancelledIDs().contains(firstRequest.requestID) }
        XCTAssertTrue(secondPane.isRunning, "Stop must not cancel a sibling run")
        await runtime.complete(requestID: secondRequest.requestID)
        await firstPane.drain().value
        await secondPane.drain().value
        try await eventually { library.canStartRun(threadID: first.id) && library.canStartRun(threadID: second.id) }
        XCTAssertEqual(library.thread(id: first.id)?.executions.last?.status, .cancelled)
        XCTAssertEqual(library.thread(id: second.id)?.executions.last?.status, .complete)
        _ = await workspace.finishNativeClose()?.value
    }

    func test75CDifferentProjectChatOpensWithoutRevokingRunningProject() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Background75C-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("Only the first project can read this".utf8).write(to: root.appendingPathComponent("sample.txt"))
        defer { _ = try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }

        let profile = WorkspaceCancellationProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let firstProject = try XCTUnwrap(NativeChatProjectReference.forFolder(root, displayName: root.lastPathComponent))
        let first = try await library.createThread(project: firstProject)
        let secondProject = try NativeChatProjectReference(key: String(repeating: "a", count: 64),
                                                           displayName: "Other project")
        let second = try await library.createThread(project: secondProject)
        let runtime = WorkspaceCancellationRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: first.id)
        let gates = RecoveryTestGates()
        let projects = ProjectWindowStore(access: WorkspaceCancellationMetadataAccess(gates: gates, profileID: profile.owner),
            reader: RecoveryReaderStub(label: "project-switch-75c", gates: gates), budget: ProjectResourceBudget())
        workspace.projects = projects
        let picker = try XCTUnwrap(projects.chooseFolder())
        projects.pickerCompleted(.success([root]), request: picker)
        projects.confirmConsent()
        await projects.waitForOpening()
        workspace.setSelectedChatProject(url: root, selection: try XCTUnwrap(projects.selection))
        try await eventually { workspace.agentAccess.isEnabled(for: projects.selection) }

        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.selectChat(threadID: first.id)
        let firstPane = try XCTUnwrap(workspace.chatStore(for: paneID))
        firstPane.draft = "Read the first project"
        XCTAssertTrue(firstPane.send())
        let firstRequest = try await runtime.nextRequest()
        XCTAssertNotNil(firstRequest.workspace)

        workspace.selectChat(threadID: second.id)
        try await eventually { workspace.chatStore(for: paneID)?.selectedThreadID == second.id }
        XCTAssertEqual(workspace.selectedChatProject, first.project)
        let firstRead = try await runtime.readProject(requestID: firstRequest.requestID)
        XCTAssertTrue(firstRead.success)
        let secondPane = try XCTUnwrap(workspace.chatStore(for: paneID))
        let blockedDraft = "Continue without the other project's tools"
        secondPane.draft = blockedDraft
        try await eventually { !workspace.isPreparingChatProjectAccess(paneID: paneID) }
        XCTAssertFalse(workspace.canSubmitChat(from: paneID))
        XCTAssertFalse(secondPane.send(), "A different project without its own approved grant cannot send")
        XCTAssertEqual(secondPane.draft, blockedDraft)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 1)
        XCTAssertTrue(firstPane.isRunning, "The original project request keeps its grant")

        await runtime.complete(requestID: firstRequest.requestID)
        try await eventually { library.canStartRun(threadID: first.id) }
        XCTAssertEqual(library.thread(id: first.id)?.executions.last?.status, .complete)
        XCTAssertTrue(library.thread(id: second.id)?.executions.isEmpty == true)
        _ = await workspace.finishNativeClose()?.value
    }

    func test75CSwitchDuringDurablePreparationKeepsExactProducer() async throws {
        let profile = WorkspaceCancellationProfile(), storage = WorkspaceCancellationStorage()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: storage)
        await library.load()
        let first = try await library.createThread(), second = try await library.createThread()
        let runtime = WorkspaceCancellationRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: first.id)
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let producer = try XCTUnwrap(workspace.chatStore(for: paneID))
        await storage.holdNextBeginExecution()
        producer.draft = "Preparing background send"
        XCTAssertTrue(producer.send())
        try await eventually { await storage.isHoldingBeginExecution() }
        workspace.selectChat(threadID: second.id)
        XCTAssertEqual(producer.selectedThreadID, first.id)
        XCTAssertTrue(producer.isRunning)
        XCTAssertTrue(library.hasRunningResponse(threadID: first.id))
        await storage.release()
        let request = try await runtime.nextRequest()
        await runtime.complete(requestID: request.requestID)
        await producer.drain().value
        try await eventually { library.canStartRun(threadID: first.id) }
        XCTAssertEqual(library.thread(id: first.id)?.executions.last?.status, .complete)
        XCTAssertTrue(library.thread(id: second.id)?.messages.isEmpty == true)
        _ = await workspace.finishNativeClose()?.value
    }

    func testReviewCancellationRequiresExactRunFenceAndLeavesOtherPaneRunning() async throws {
        let runtime = WorkspaceCancellationRuntime()
        let first = try workspaceBinding()
        let second = try NativeWorkspaceRunBinding(configuration: first.configuration) { _, _ in
            .init(success: false, output: "unused")
        }
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            workspaceBinding: { first })
        let other = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            workspaceBinding: { second })
        pane.draft = "Original response"; XCTAssertTrue(pane.send())
        let original = try await runtime.nextRequest()
        other.draft = "Other response"; XCTAssertTrue(other.send())
        let unrelated = try await runtime.nextRequest(after: original.requestID)

        XCTAssertFalse(other.cancelWorkspaceRun(publicationFence: first.publicationFence))
        XCTAssertFalse(pane.cancelWorkspaceRun(publicationFence: second.publicationFence))
        XCTAssertTrue(pane.cancelWorkspaceRun(publicationFence: first.publicationFence))
        XCTAssertTrue(first.cancellationIntent.isCancelled)
        XCTAssertFalse(second.cancellationIntent.isCancelled)
        XCTAssertFalse(first.publicationFence.authorize(grantID: first.configuration.grantId))
        XCTAssertTrue(second.publicationFence.authorize(grantID: second.configuration.grantId))
        await pane.drain().value
        XCTAssertTrue(other.isRunning)
        XCTAssertFalse(pane.cancelWorkspaceRun(publicationFence: first.publicationFence))
        let cancellations = await runtime.cancelledIDs()
        XCTAssertEqual(cancellations, [original.requestID])
        await runtime.complete(requestID: unrelated.requestID)
        try await eventually { !other.isRunning }
    }

    func testDetachedPresentationWithdrawsWorkspaceAuthorityBeforeRejoin() async throws {
        let profile = WorkspaceCancellationProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let runtime = WorkspaceCancellationRuntime()
        let binding = try workspaceBinding()
        let source = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            workspaceBinding: { binding }, library: library)
        source.select(threadID: thread.id)
        source.draft = "Read this project"
        XCTAssertTrue(source.send())
        let request = try await runtime.nextRequest()
        XCTAssertTrue(source.detachRunningPresentation())
        XCTAssertTrue(binding.cancellationIntent.isCancelled)
        XCTAssertFalse(binding.publicationFence.authorize(grantID: binding.configuration.grantId))
        let rejoined = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            library: library)
        rejoined.select(threadID: thread.id)
        try await eventually { !rejoined.isRunning }
        let cancellations = await runtime.cancelledIDs()
        XCTAssertEqual(cancellations, [request.requestID])
        XCTAssertEqual(library.thread(id: thread.id)?.executions.last?.status, .cancelled)
        await rejoined.retire().value
    }

    func test74VUnrequestedRuntimeCancellationOffersRetryWithReason() async throws {
        let profile = WorkspaceCancellationProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let runtime = WorkspaceCancellationRuntime()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library)
        pane.select(threadID: thread.id)
        pane.draft = "Cancel outside the pane"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta("Transient response"), requestID: request.requestID)
        try await eventually { pane.streamingResponse == "Transient response" }

        await runtime.failCancelled(requestID: request.requestID)
        try await eventually { !pane.isRunning }

        XCTAssertFalse(pane.isRunning)
        XCTAssertEqual(pane.state, .failed)
        XCTAssertEqual(pane.errorMessage, "Fusion stopped this turn before it received a complete reply. Try again.")
        XCTAssertEqual(pane.streamingResponse, "")
        let durable = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(durable.messages.map(\.role), [.user])
        XCTAssertEqual(durable.executions.map(\.status), [.error])
        XCTAssertEqual(durable.executions.last?.failureCode, .responseFailure)
        guard case .terminal(_, let terminal) = pane.transcriptItems.last else {
            return XCTFail("Expected the durable failure transcript row")
        }
        XCTAssertEqual(terminal.title, "Failed")
        XCTAssertEqual(terminal.detail, "Fusion stopped this turn before it received a complete reply. Try again.")
        XCTAssertTrue(terminal.isRetryEligible)
        let initiatedCancellations = await runtime.cancelledIDs()
        XCTAssertEqual(initiatedCancellations, [], "The pane did not initiate this cancellation")
    }

    func test75CRevokedCapturedGrantCannotBeReplacedDuringDurablePreparation() async throws {
        let profile = WorkspaceCancellationProfile(), storage = WorkspaceCancellationStorage()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let runtime = WorkspaceCancellationRuntime()
        let captured = try workspaceBinding(), replacement = try workspaceBinding()
        var currentBinding = captured
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            workspaceBinding: { currentBinding }, library: library)
        // A current-admission lookup will permit the replacement. It must not
        // authorize the request already prepared with the revoked original.
        pane.projectSendBlock = {
            currentBinding.publicationFence.authorize(grantID: currentBinding.configuration.grantId)
                ? nil : "Reconnect the original project before sending."
        }
        pane.select(threadID: thread.id)
        await storage.holdNextBeginExecution()
        let rawPrompt = "  Preserve this exact rejected prompt\n"
        pane.draft = rawPrompt
        XCTAssertTrue(pane.send())
        try await eventually { await storage.isHoldingBeginExecution() }
        guard case .preparing = pane.state else {
            await storage.release()
            return XCTFail("The original send must remain in durable preparation")
        }
        captured.publicationFence.revoke()
        currentBinding = replacement
        XCTAssertFalse(captured.publicationFence.authorize(grantID: captured.configuration.grantId))
        XCTAssertTrue(replacement.publicationFence.authorize(grantID: replacement.configuration.grantId))
        XCTAssertNil(pane.projectSendBlock(), "Fresh admission is allowed, but the captured grant stays revoked")
        await storage.release()
        try await eventually { await runtime.requestCount() > 0 || (!pane.isRunning && library.canStartRun(threadID: thread.id)) }
        let starts = await runtime.requestCount()
        XCTAssertEqual(starts, 0, "The revoked captured grant must prevent the prepared runtime from starting")
        XCTAssertEqual(pane.draft, rawPrompt, "Pre-dispatch rejection preserves exact draft bytes")
        // Drain the deliberately unsafe baseline without masking its assertions.
        if starts != 0 {
            pane.cancel()
            try await eventually { library.canStartRun(threadID: thread.id) }
            await pane.retire().value
            return
        }
        let rejected = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(rejected.messages.filter { $0.role == .user }.count, 1)
        XCTAssertEqual(rejected.executions.count, 1)
        XCTAssertNotEqual(rejected.executions.last?.status, .running)

        // One later explicit Send under the replacement grant retries this saved
        // rejected turn in the same chat; the provider must receive it only once.
        XCTAssertTrue(pane.send())
        let retry = try await runtime.nextRequest()
        XCTAssertEqual(retry.workspace?.grantId, replacement.configuration.grantId)
        let promptOccurrences = retry.history.filter { $0.role == .user && $0.content == retry.prompt }.count + 1
        XCTAssertEqual(promptOccurrences, 1, "The saved rejected prompt must not also be replayed as history")
        XCTAssertEqual(retry.prompt, rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines))
        await runtime.complete(requestID: retry.requestID)
        try await eventually { library.canStartRun(threadID: thread.id) }
        XCTAssertEqual(library.threads.map(\.id), [thread.id])
        XCTAssertEqual(library.thread(id: thread.id)?.executions.count, 2)
        XCTAssertEqual(library.thread(id: thread.id)?.executions.last?.status, .complete)
        XCTAssertTrue(pane.draft.isEmpty)
        await pane.retire().value
    }

    func testWorkspaceCancellationWhilePreparingMarksIntentAndNeverStartsRuntime() async throws {
        let profile = WorkspaceCancellationProfile()
        let storage = WorkspaceCancellationStorage()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let runtime = WorkspaceCancellationRuntime()
        let binding = try workspaceBinding()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            workspaceBinding: { binding }, library: library)
        pane.select(threadID: thread.id)
        await storage.holdNextBeginExecution()
        pane.draft = "Cancel during durable preparation"
        XCTAssertTrue(pane.send())
        try await eventually { await storage.isHoldingBeginExecution() }
        guard case .preparing(let requestID) = pane.state else {
            await storage.release()
            return XCTFail("Workspace run did not remain in preparation")
        }

        pane.cancelWorkspaceRun()
        XCTAssertEqual(pane.state, .cancelling(requestID: requestID))
        XCTAssertTrue(binding.cancellationIntent.isCancelled)
        try await eventually { await runtime.cancelledIDs() == [requestID] }

        await storage.release()
        await pane.drain().value
        try await eventually { pane.state == .idle }
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)
        let durable = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(durable.messages.map(\.role), [.user])
        XCTAssertEqual(durable.executions.map(\.status), [.cancelled])
    }

    func testWorkspaceStoreModeChangeCancelsMatchingRunningWorkspaceRequest() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionWorkspaceCancellation-" + UUID().uuidString,
            isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = WorkspaceCancellationProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let project = try XCTUnwrap(NativeChatProjectReference.forFolder(root, displayName: root.lastPathComponent))
        let thread = try await library.createThread(project: project)
        let settings = NativeAgentApprovalSettings()
        let runtime = WorkspaceCancellationRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, agentApprovalSettings: settings)
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)

        let gates = RecoveryTestGates()
        let access = WorkspaceCancellationMetadataAccess(gates: gates, profileID: profile.owner)
        let projects = ProjectWindowStore(access: access,
            reader: RecoveryReaderStub(label: "workspace-cancellation", gates: gates), budget: ProjectResourceBudget())
        workspace.projects = projects
        let picker = try XCTUnwrap(projects.chooseFolder())
        projects.pickerCompleted(.success([root]), request: picker)
        projects.confirmConsent()
        await projects.waitForOpening()
        try await eventually { workspace.agentAccess.isEnabled(for: projects.selection) }

        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
        workspace.selectChat(threadID: thread.id)
        pane.draft = "Run with the granted workspace"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        XCTAssertNotNil(request.workspace)
        try await eventually { pane.state == .running(requestID: request.requestID) }

        settings.setMode(.fullAccess)
        XCTAssertEqual(pane.state, .cancelling(requestID: request.requestID))
        try await eventually { await runtime.cancelledIDs() == [request.requestID] }
        await pane.drain().value
        try await eventually { pane.state == .idle }

        let durable = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(durable.executions.map(\.status), [.cancelled])
        workspace.agentAccess.disconnect()
        _ = await workspace.finishNativeClose()?.value
    }

    func testWorkspaceStoreModeChangeLeavesTextOnlyRequestRunning() async throws {
        let profile = WorkspaceCancellationProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let settings = NativeAgentApprovalSettings()
        let runtime = WorkspaceCancellationRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, agentApprovalSettings: settings)
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
        workspace.selectChat(threadID: thread.id)
        pane.draft = "Text only"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        XCTAssertNil(request.workspace)
        try await eventually { pane.state == .running(requestID: request.requestID) }

        settings.setMode(.fullAccess)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(pane.state, .running(requestID: request.requestID))
        XCTAssertTrue(pane.isRunning)
        let textOnlyCancellations = await runtime.cancelledIDs()
        XCTAssertEqual(textOnlyCancellations, [])

        await runtime.complete(requestID: request.requestID)
        try await eventually { pane.state == .idle }
        _ = await workspace.finishNativeClose()?.value
    }

    func testCancelledStaleIntentDoesNotCancelANewerWorkspaceRequest() async throws {
        let runtime = WorkspaceCancellationRuntime()
        let first = try workspaceBinding(), second = try workspaceBinding()
        let bindings = WorkspaceBindingSequence([first, second])
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            workspaceBinding: { try bindings.next() })

        pane.draft = "First workspace request"
        XCTAssertTrue(pane.send())
        let firstRequest = try await runtime.nextRequest()
        await runtime.complete(requestID: firstRequest.requestID)
        try await eventually { pane.state == .idle }

        first.cancellationIntent.cancel()
        pane.draft = "New workspace request"
        XCTAssertTrue(pane.send())
        let secondRequest = try await runtime.nextRequest(after: firstRequest.requestID)
        try await eventually { pane.state == .running(requestID: secondRequest.requestID) }
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertTrue(first.cancellationIntent.isCancelled)
        XCTAssertFalse(second.cancellationIntent.isCancelled)
        XCTAssertEqual(pane.state, .running(requestID: secondRequest.requestID))
        let newerRequestCancellations = await runtime.cancelledIDs()
        XCTAssertEqual(newerRequestCancellations, [])
        await runtime.complete(requestID: secondRequest.requestID)
        try await eventually { pane.state == .idle }
    }

    private func workspaceBinding() throws -> NativeWorkspaceRunBinding {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        return try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            .init(success: false, output: "unused")
        }
    }

    private func eventually(timeout: Duration = .seconds(3),
                            _ condition: @escaping @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
private final class WorkspaceBindingSequence {
    private var values: [NativeWorkspaceRunBinding]
    init(_ values: [NativeWorkspaceRunBinding]) { self.values = values }
    func next() throws -> NativeWorkspaceRunBinding {
        guard !values.isEmpty else { throw NativeRuntimeError.cancelled }
        return values.removeFirst()
    }
}

private actor WorkspaceCancellationRuntime: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    private var cancellations: [String] = []
    private var handlers: [String: NativeWorkspaceToolHandler] = [:]

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        stream(for: request)
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest,
                            toolHandler: NativeWorkspaceToolHandler?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        stream(for: request)
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest,
                            toolHandler: NativeWorkspaceToolHandler?,
                            subscriptionBinding: NativeSubscriptionRunBinding?,
                            workspaceBinding: NativeWorkspaceRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        guard !request.provider.kind.isSubscription, subscriptionBinding == nil,
              request.workspace == workspaceBinding?.configuration,
              workspaceBinding != nil || toolHandler == nil else {
            return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
        }
        return stream(for: request, handler: toolHandler)
    }

    nonisolated private func stream(for request: NativeRuntimeGenerateRequest, handler: NativeWorkspaceToolHandler? = nil) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.register(request, continuation: continuation, handler: handler) }
        }
    }

    func cancel(requestID: String) {
        if !cancellations.contains(requestID) { cancellations.append(requestID) }
        streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled)
    }

    func emit(_ event: NativeRuntimeEvent, requestID: String) {
        streams[requestID]?.yield(event)
    }

    func complete(requestID: String) {
        streams[requestID]?.yield(.completed(text: "Completed", finishReason: "stop", usage: nil))
        streams.removeValue(forKey: requestID)?.finish()
    }

    func failCancelled(requestID: String) {
        streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled)
    }

    func nextRequest(after requestID: String? = nil) async throws -> NativeRuntimeGenerateRequest {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while true {
            if let request = requests.first(where: { requestID == nil || $0.requestID != requestID }) { return request }
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func readProject(requestID: String) async throws -> NativeWorkspaceToolResult {
        guard let request = requests.first(where: { $0.requestID == requestID }),
              let configuration = request.workspace, let handler = handlers[requestID] else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        return await handler(.init(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId,
            toolName: "readFile", arguments: .init(path: "sample.txt")), .unmanaged)
    }

    func cancelledIDs() -> [String] { cancellations }
    func requestCount() -> Int { requests.count }

    private func register(_ request: NativeRuntimeGenerateRequest,
                          continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation,
                          handler: NativeWorkspaceToolHandler?) {
        handlers[request.requestID] = handler
        requests.append(request)
        streams[request.requestID] = continuation
        continuation.yield(.accepted)
    }
}

private actor WorkspaceCancellationProfile: NativeDeviceProfileProviding {
    nonisolated let owner = LocalProfileID()
    private var sequence: UInt64 = 0
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private actor WorkspaceCancellationStorage: NativeChatThreadStoring {
    private let base = NativeChatThreadMemoryStorage()
    private var holdBeginExecution = false
    private var beginExecutionEntered = false
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        try await base.load(ownerID: ownerID)
    }

    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        if holdBeginExecution, mutation.kind == .beginExecution {
            holdBeginExecution = false
            beginExecutionEntered = true
            if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
        }
        return try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
    }

    func holdNextBeginExecution() {
        holdBeginExecution = true
        beginExecutionEntered = false
        released = false
    }

    func isHoldingBeginExecution() -> Bool { beginExecutionEntered && !released }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor WorkspaceCancellationMetadataAccess: ProjectAccessServing {
    private let base: RecoveryAccessStub
    private let profileID: LocalProfileID
    init(gates: RecoveryTestGates, profileID: LocalProfileID) {
        base = RecoveryAccessStub(gates: gates); self.profileID = profileID
    }

    func loadProfile() async throws -> LocalProfileID { _ = try await base.loadProfile(); return profileID }
    func rememberedGrants() async throws -> [ProjectGrantRecord] { [] }

    func prepareSelection(pickerURL: URL, windowID: UUID, requestID: UUID,
                          persistence: ProjectGrantPersistence) async throws -> ProjectSelectionContext {
        let prior = try await base.prepareSelection(pickerURL: pickerURL, windowID: windowID,
            requestID: requestID, persistence: persistence)
        let descriptor = try AgentWorkspaceRoot.openAbsoluteDirectory(pickerURL.path)
        return ProjectSelectionContext(requestID: prior.requestID, windowID: prior.windowID,
            profileID: profileID, grantID: prior.grantID, grantRevision: prior.grantRevision,
            rootIdentity: try ProjectDescriptorIdentity.read(descriptor.value).fileIdentity,
            displayName: pickerURL.lastPathComponent, persistence: prior.persistence)
    }

    func publishSelection(_ selection: ProjectSelectionContext) async throws -> ProjectSelectionContext {
        try await base.publishSelection(selection)
    }
    func acknowledgeSelection(_ selection: ProjectSelectionContext) async throws {
        try await base.acknowledgeSelection(selection)
    }
    func cancelSelection(requestID: UUID, windowID: UUID) async throws {
        try await base.cancelSelection(requestID: requestID, windowID: windowID)
    }
    func childLease(grantID: ProjectGrantID, windowID: UUID) async throws -> any ProjectReaderRootLease {
        try await base.childLease(grantID: grantID, windowID: windowID)
    }
    func closeWindow(_ windowID: UUID) async throws { try await base.closeWindow(windowID) }
    func forget(_ prior: ProjectGrantRecord) async throws { try await base.forget(prior) }
}
