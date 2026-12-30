import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceSelectedProjectChatTests: XCTestCase {
    func test75MOpeningAProjectGivesItsNewChatsSeparateWorkingGrants() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/Fusion75M-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        try Data("Synthetic project".utf8).write(to: root.appendingPathComponent("README.md"))
        let metadata = SelectedProjectMetadataAccess(gates: RecoveryTestGates())
        let profile = SelectedProjectProfile(owner: await metadata.base.profile)
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let runtime = SelectedProjectRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        let owner = ProjectWindowStore(access: metadata,
            reader: RecoveryReaderStub(label: "75m", gates: RecoveryTestGates()), budget: ProjectResourceBudget())
        workspace.projects = owner
        owner.pickerCompleted(.success([root]), request: try XCTUnwrap(owner.chooseFolder()))
        owner.rememberAccess = false
        owner.confirmConsent()
        await owner.waitForOpening()
        let project = try XCTUnwrap(workspace.selectedChatProject)
        let a = try await library.createThread(project: project)
        let b = try await library.createThread(project: project)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        var grantIDs: [String] = []
        for (offset, thread) in [a, b].enumerated() {
            workspace.selectChat(threadID: thread.id)
            let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
            try await wait { chat.selectedThreadID == thread.id && !workspace.isPreparingChatProjectAccess(paneID: paneID) }
            chat.draft = "Read the synthetic project."
            XCTAssertTrue(chat.send())
            let request = try await runtime.request(number: offset + 1)
            let grant = try XCTUnwrap(request.workspace)
            XCTAssertTrue(Set(["listDirectory", "readFile", "createFile", "runCommand"]).isSubset(of: Set(grant.tools)))
            let result = try await runtime.call(.init(callID: UUID().uuidString.lowercased(),
                grantID: grant.grantId, toolName: "readFile", arguments: .init(path: "README.md")),
                requestID: request.requestID)
            XCTAssertTrue(result.success)
            grantIDs.append(grant.grantId)
            await runtime.complete(requestID: request.requestID)
            try await wait { library.canStartRun(threadID: thread.id) }
        }
        XCTAssertEqual(Set(grantIDs).count, 2)
        _ = await workspace.finishNativeClose()?.value
    }

    func testFreshChatFolderConsentGrantsToolsOnlyToTheInitiatingChat() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionChatFolder-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let profile = SelectedProjectProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let a = try await library.createThread(), b = try await library.createThread()
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        let gates = RecoveryTestGates()
        let owner = ProjectWindowStore(access: SelectedProjectMetadataAccess(gates: gates),
            reader: RecoveryReaderStub(label: "new-chat-folder", gates: gates), budget: ProjectResourceBudget())
        workspace.projects = owner
        workspace.selectChat(threadID: a.id)
        let paneID = workspace.layout.workPanel.primaryPaneID
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        try await wait { chat.selectedThreadID == a.id }
        workspace.openProjectForAgent(from: chat, threadID: a.id, selectionGeneration: chat.selectionGeneration)
        XCTAssertTrue(owner.isChatAgentFolderConsent)
        let request = try XCTUnwrap(owner.requestID)
        owner.pickerCompleted(.success([root]), request: request)
        XCTAssertFalse(workspace.agentAccess(for: paneID).allowsEditing)
        owner.confirmConsent()
        await owner.waitForOpening()
        try await wait { workspace.agentAccess(for: paneID).allowsEditing }
        XCTAssertTrue(workspace.agentAccess(for: paneID).allowsCommands)
        workspace.selectChat(threadID: b.id)
        try await wait { chat.selectedThreadID == b.id }
        XCTAssertFalse(workspace.agentAccess(for: paneID).allowsEditing)
        XCTAssertFalse(workspace.agentAccess(for: paneID).allowsCommands)
        _ = await workspace.finishNativeClose()?.value
    }

    func testRealRequestBindingKeepsChatUpgradesSeparateAndRejectsThreadABA() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionChatGrantBinding-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        try Data("shared authorized reads".utf8).write(to: root.appendingPathComponent("value.txt"))
        let gates = RecoveryTestGates()
        let metadata = SelectedProjectMetadataAccess(gates: gates)
        let profile = SelectedProjectProfile(owner: await metadata.base.profile)
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let project = try XCTUnwrap(NativeChatProjectReference.forFolder(root, displayName: "Fixture"))
        let a = try await library.createThread(project: project)
        let b = try await library.createThread(project: project)
        let runtime = SelectedProjectRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: a.id)
        let owner = ProjectWindowStore(access: metadata,
            reader: RecoveryReaderStub(label: "chat-grant", gates: gates), budget: ProjectResourceBudget())
        workspace.projects = owner
        let requestID = try XCTUnwrap(owner.chooseFolder())
        owner.pickerCompleted(.success([root]), request: requestID)
        owner.confirmConsent()
        await owner.waitForOpening()
        let selected = try XCTUnwrap(owner.selection)
        let chatID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: chatID))
        try await wait { workspace.agentAccess(for: chatID).isEnabled(for: selected) }
        chat.draft = "Read A with its existing capabilities"
        XCTAssertTrue(chat.send())
        let first = try await runtime.request(number: 1)
        let firstGrant = try XCTUnwrap(first.workspace)
        XCTAssertTrue(firstGrant.tools.contains("createFile"))
        XCTAssertTrue(firstGrant.tools.contains("runCommand"))
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: firstGrant.grantId,
            toolName: "readFile", arguments: .init(path: "value.txt"))
        let firstResult = try await runtime.call(call, requestID: first.requestID)
        XCTAssertTrue(firstResult.success)
        let fence = try XCTUnwrap(firstResult.publicationFence)
        let generation = chat.selectionGeneration
        workspace.selectChat(threadID: b.id)
        let bPresentation = try XCTUnwrap(workspace.chatStore(for: chatID))
        XCTAssertFalse(bPresentation === chat, "The retained A producer is not B's visible presentation")
        XCTAssertEqual(chat.selectedThreadID, a.id)
        XCTAssertEqual(chat.selectionGeneration, generation)
        XCTAssertTrue(chat.isRunning)
        XCTAssertTrue(fence.authorize(grantID: firstGrant.grantId))
        let backgroundA = try await runtime.call(.init(callID: UUID().uuidString.lowercased(),
            grantID: firstGrant.grantId, toolName: "readFile", arguments: .init(path: "value.txt")),
            requestID: first.requestID)
        XCTAssertTrue(backgroundA.success, "Navigation preserves only the original A request's authority")

        bPresentation.draft = "Read B with its own project grant"
        try await wait { bPresentation.canSend }
        XCTAssertTrue(bPresentation.send())
        let second = try await runtime.request(number: 2)
        let secondGrant = try XCTUnwrap(second.workspace)
        XCTAssertTrue(secondGrant.tools.contains("createFile"))
        XCTAssertTrue(secondGrant.tools.contains("runCommand"))
        XCTAssertNotEqual(firstGrant.grantId, secondGrant.grantId)
        let crossed = try await runtime.call(.init(callID: UUID().uuidString.lowercased(),
            grantID: firstGrant.grantId, toolName: "readFile", arguments: .init(path: "value.txt")),
            requestID: second.requestID)
        XCTAssertFalse(crossed.success, "B must never use A's grant")
        let ownRead = try await runtime.call(.init(callID: UUID().uuidString.lowercased(),
            grantID: secondGrant.grantId, toolName: "readFile", arguments: .init(path: "value.txt")),
            requestID: second.requestID)
        XCTAssertTrue(ownRead.success)
        await runtime.complete(requestID: second.requestID)
        try await wait { !bPresentation.isRunning && library.canStartRun(threadID: b.id) }

        workspace.selectChat(threadID: a.id)
        let aPresentation = try XCTUnwrap(workspace.chatStore(for: chatID))
        XCTAssertFalse(aPresentation === chat)
        XCTAssertTrue(aPresentation.isRunning)
        XCTAssertTrue(fence.authorize(grantID: firstGrant.grantId), "Returning joins the same still-live run")
        workspace.stopFocusedChat() // Explicit Stop is the revocation boundary, not navigation.
        try await wait { !chat.isRunning && library.canStartRun(threadID: a.id) }
        XCTAssertFalse(fence.authorize(grantID: firstGrant.grantId))
        let stale = try await runtime.call(call, requestID: first.requestID)
        XCTAssertFalse(stale.success, "An explicitly stopped A request cannot revive")
        let stoppedGeneration = aPresentation.selectionGeneration
        workspace.selectChat(threadID: b.id)
        workspace.selectChat(threadID: a.id)
        XCTAssertNotEqual(aPresentation.selectionGeneration, stoppedGeneration)
        XCTAssertFalse(fence.authorize(grantID: firstGrant.grantId), "Thread ABA cannot revive the stopped run fence")
        let currentA = try XCTUnwrap(workspace.chatStore(for: chatID))
        currentA.draft = "Use A's retained session grant in a new request"
        XCTAssertTrue(currentA.send())
        let third = try await runtime.request(number: 3)
        XCTAssertEqual(third.workspace?.grantId, firstGrant.grantId)
        XCTAssertEqual(third.workspace?.tools, firstGrant.tools)
        XCTAssertFalse(fence.authorize(grantID: firstGrant.grantId), "A new request cannot revive an old result fence")
        let stillStale = try await runtime.call(call, requestID: first.requestID)
        XCTAssertFalse(stillStale.success)
        let newRead = try await runtime.call(.init(callID: UUID().uuidString.lowercased(),
            grantID: firstGrant.grantId, toolName: "readFile", arguments: .init(path: "value.txt")),
            requestID: third.requestID)
        XCTAssertTrue(newRead.success)
        await runtime.complete(requestID: third.requestID)
        try await wait { !currentA.isRunning && library.canStartRun(threadID: a.id) }
        _ = await workspace.finishNativeClose()?.value
    }

    func testChatProjectPickerRequiresExplicitConsentAndPreservesDraftsAndUndo() async throws {
        let root = try disposablePath("fusion-chat-reconnect")
        let intended = root.appendingPathComponent("intended/project")
        let other = root.appendingPathComponent("other/project")
        for url in [intended, other] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = SelectedProjectProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(intended, displayName: "Project A"))
        let thread = try await library.createThread(project: reference)
        let sibling = try await library.createThread()
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: sibling.id)
        let gates = RecoveryTestGates()
        let owner = ProjectWindowStore(access: SelectedProjectMetadataAccess(gates: gates),
            reader: RecoveryReaderStub(label: "reconnect", gates: gates), budget: ProjectResourceBudget())
        workspace.projects = owner
        workspace.selectChat(threadID: thread.id)
        let chatID = workspace.layout.workPanel.primaryPaneID
        let chat = try XCTUnwrap(workspace.chatStore(for: chatID))
        try await wait { chat.selectedThreadID == thread.id }
        XCTAssertNil(owner.selection)
        XCTAssertTrue(workspace.canOpenProject(from: chat))
        let generation = chat.selectionGeneration
        func choose() throws -> UUID {
            let current = owner.selection
            workspace.openProject(from: chat, threadID: thread.id, selectionGeneration: generation, owner: owner)
            XCTAssertTrue(owner.isChoosingFolder)
            XCTAssertEqual(owner.phase, current == nil ? .picking : .idle)
            XCTAssertEqual(owner.selection, current)
            return try XCTUnwrap(owner.requestID)
        }
        // A stale association alone must never open a folder or enable the agent.
        XCTAssertFalse(workspace.agentAccess.isEnabled(for: owner.selection))
        var request = try choose()
        XCTAssertNil(owner.selection)
        XCTAssertNil(owner.consentURL)
        owner.pickerCancelled(request: request)
        XCTAssertNil(owner.selection)
        XCTAssertEqual(library.thread(id: thread.id), thread)
        workspace.add(.code)
        let codeID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        workspace.createNewFile(paneID: codeID)
        let buffer = try XCTUnwrap(owner.editors.pane(paneID: codeID)?.selectedBuffer)
        try buffer.session.replaceText("unsaved baseline")
        try buffer.session.replaceText("unsaved correction")
        chat.draft = "Keep this unsent draft"

        request = try choose()
        owner.pickerCompleted(.success([other]), request: request)
        XCTAssertNil(owner.selection, "A picker selection is not consent")
        owner.cancelConsent()
        XCTAssertNil(owner.selection)
        request = try choose()
        owner.pickerCompleted(.success([other]), request: request)
        owner.confirmConsent()
        await owner.waitForOpening()
        let selectedOther = try XCTUnwrap(owner.selection)
        XCTAssertFalse(workspace.chatProjectMatchesSelection(paneID: chatID), "Same folder name is not the same identity")
        XCTAssertEqual(workspace.associatedProject(for: chatID), reference)
        XCTAssertFalse(workspace.agentAccess.isEnabled(for: selectedOther))
        request = try choose()
        owner.pickerCancelled(request: request)
        XCTAssertEqual(owner.selection, selectedOther)
        XCTAssertFalse(workspace.agentAccess.isEnabled(for: owner.selection))

        request = try choose()
        owner.pickerCompleted(.success([intended]), request: request)
        owner.confirmConsent()
        await owner.waitForOpening()
        XCTAssertTrue(workspace.chatProjectMatchesSelection(paneID: chatID))
        XCTAssertFalse(workspace.canOpenProject(from: chat), "Old recovery action must not reopen a now-matching project")
        workspace.openProject(from: chat, threadID: thread.id, selectionGeneration: generation, owner: owner)
        XCTAssertEqual(owner.phase, .idle)
        XCTAssertFalse(workspace.agentAccess.isEnabled(for: owner.selection), "Browse Only stays Browse Only")
        XCTAssertEqual(chat.draft, "Keep this unsent draft")
        XCTAssertTrue(owner.editors.pane(paneID: codeID)?.selectedBuffer === buffer)
        XCTAssertEqual(buffer.document.text, "unsaved correction")
        XCTAssertTrue(buffer.session.undo())
        XCTAssertEqual(buffer.document.text, "unsaved baseline")
        XCTAssertEqual(library.thread(id: thread.id), thread)
        XCTAssertEqual(library.thread(id: sibling.id), sibling)
        _ = await workspace.finishNativeClose()?.value
    }

    func testChatProjectPickerRejectsStaleMenuBusyAndRunningChat() async throws {
        let profile = SelectedProjectProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let a = try await library.createThread(), b = try await library.createThread()
        let runtime = SelectedProjectRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        let gates = RecoveryTestGates()
        let owner = ProjectWindowStore(access: SelectedProjectMetadataAccess(gates: gates),
            reader: RecoveryReaderStub(label: "stale", gates: gates), budget: ProjectResourceBudget())
        workspace.projects = owner
        workspace.selectChat(threadID: a.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: workspace.layout.workPanel.primaryPaneID))
        let generation = chat.selectionGeneration
        workspace.selectChat(threadID: b.id)
        workspace.openProject(from: chat, threadID: a.id, selectionGeneration: generation, owner: owner)
        XCTAssertNil(owner.requestID)
        workspace.selectChat(threadID: a.id)
        XCTAssertNotEqual(chat.selectionGeneration, generation)
        workspace.openProject(from: chat, threadID: a.id, selectionGeneration: generation, owner: owner)
        XCTAssertNil(owner.requestID, "Returning to the same thread must not revive a retained menu")
        let currentGeneration = chat.selectionGeneration
        func attempt() { workspace.openProject(from: chat, threadID: a.id, selectionGeneration: currentGeneration, owner: owner) }
        workspace.requestChatDelete(threadID: a.id)
        XCTAssertFalse(workspace.canOpenProject(from: chat)); attempt()
        XCTAssertNil(owner.requestID)
        workspace.cancelChatDelete()
        let pendingPicker = try XCTUnwrap(owner.chooseFolder())
        XCTAssertFalse(workspace.canOpenProject(from: chat)); attempt()
        XCTAssertEqual(owner.requestID, pendingPicker)
        owner.pickerCancelled(request: pendingPicker)
        chat.draft = "Synthetic running request"
        XCTAssertTrue(chat.send())
        _ = try await runtime.request(number: 1)
        XCTAssertFalse(workspace.canOpenProject(from: chat)); attempt()
        XCTAssertNil(owner.requestID)
        chat.cancel()
        _ = await chat.drain().value
        try await wait { !chat.isRunning && library.canStartRun(threadID: a.id) }
        let replacement = ProjectWindowStore(access: SelectedProjectMetadataAccess(gates: gates),
            reader: RecoveryReaderStub(label: "replacement", gates: gates), budget: ProjectResourceBudget())
        workspace.projects = replacement
        attempt()
        XCTAssertNil(owner.requestID); XCTAssertNil(replacement.requestID)
        await owner.close()
        _ = await workspace.finishNativeClose()?.value
        XCTAssertFalse(workspace.canOpenProject(from: chat))
        workspace.openProject(from: chat, threadID: a.id, selectionGeneration: chat.selectionGeneration, owner: replacement)
        XCTAssertNil(replacement.requestID)
    }

    func testDifferentProjectChatWaitsUntilFolderOperationFinishes() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionBusyChatSwitch-" + UUID().uuidString)
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = SelectedProjectProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let threadA = try await library.createThread(project: XCTUnwrap(NativeChatProjectReference.forFolder(a, displayName: "A")))
        let threadB = try await library.createThread(project: XCTUnwrap(NativeChatProjectReference.forFolder(b, displayName: "B")))
        _ = try await library.createThread()
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        let gates = RecoveryTestGates()
        let owner = ProjectWindowStore(access: SelectedProjectMetadataAccess(gates: gates),
            reader: RecoveryReaderStub(label: "busy", gates: gates), budget: ProjectResourceBudget())
        workspace.projects = owner
        for url in [a, b] {
            let request = try XCTUnwrap(owner.chooseFolder())
            owner.pickerCompleted(.success([url]), request: request)
            owner.confirmConsent()
            await owner.waitForOpening()
        }
        workspace.selectChat(threadID: threadB.id)
        let selectedB = try XCTUnwrap(owner.selection)
        let pickerRequest = try XCTUnwrap(owner.chooseFolder())
        XCTAssertFalse(owner.canChooseFolder)
        XCTAssertFalse(owner.isRestoringProject)
        XCTAssertFalse(workspace.hasPendingConfirmation, "Exercise project-operation admission, not a confirmation guard")
        workspace.selectChat(threadID: threadA.id)
        // Give the asynchronous selection route time to run while the operation
        // stays busy. Previously it selected A after restoration returned false.
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(10))
            XCTAssertEqual(workspace.focusedChatThreadID, threadB.id)
            XCTAssertEqual(owner.selection, selectedB)
        }
        owner.pickerCancelled(request: pickerRequest)
        XCTAssertTrue(owner.canChooseFolder)
        workspace.selectChat(threadID: threadA.id)
        try await wait { workspace.focusedChatThreadID == threadA.id }
        XCTAssertEqual(owner.selection?.displayName, "a")
        _ = await workspace.finishNativeClose()?.value
    }

    func testActualWorkspaceBindingSeparatesAssociatedProjectsAndAllowsUnassignedChat() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionWorkspaceBinding-" + UUID().uuidString)
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        try Data("project A only".utf8).write(to: a.appendingPathComponent("value.txt"))
        try Data("project B only".utf8).write(to: b.appendingPathComponent("value.txt"))
        let gates = RecoveryTestGates()
        let metadata = SelectedProjectMetadataAccess(gates: gates)
        let profile = SelectedProjectProfile(owner: await metadata.base.profile)
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let threadA = try await library.createThread(project: XCTUnwrap(NativeChatProjectReference.forFolder(a, displayName: "A")))
        let threadB = try await library.createThread(project: XCTUnwrap(NativeChatProjectReference.forFolder(b, displayName: "B")))
        let unassigned = try await library.createThread()
        let runtime = SelectedProjectRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        // Millisecond timestamp ties can initially select A by UUID. Establish
        // another chat so waiting for A below also waits for its restoration.
        workspace.selectChat(threadID: unassigned.id)
        XCTAssertEqual(workspace.focusedChatThreadID, unassigned.id)
        let owner = ProjectWindowStore(access: metadata,
            reader: RecoveryReaderStub(label: "selected", gates: gates), budget: ProjectResourceBudget())
        workspace.projects = owner
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: chatID))
        defer { workspace.agentAccess.disconnect() }

        func open(_ url: URL) async throws {
            let request = try XCTUnwrap(owner.chooseFolder())
            owner.pickerCompleted(.success([url]), request: request)
            owner.confirmConsent()
            await owner.waitForOpening()
            try await wait { owner.phase == .idle && workspace.selectedChatProject?.key == NativeChatProjectReference.forFolder(url, displayName: url.lastPathComponent)?.key }
        }
        // Both roots were explicitly approved before chat-driven restoration.
        try await open(a)
        try await open(b)
        workspace.selectChat(threadID: threadA.id)
        try await wait { workspace.focusedChatThreadID == threadA.id }
        XCTAssertTrue(workspace.chatProjectMatchesSelection(paneID: chatID))
        let restoredA = try XCTUnwrap(owner.selection)
        XCTAssertTrue(restoredA.allowsAgentReading, "Restoration must preserve the explicit read consent")
        try await wait { workspace.agentAccess(for: chatID).isEnabled(for: restoredA) }
        chat.draft = "Inspect the current folder"; XCTAssertTrue(chat.send())
        let restored = try await runtime.request(number: 1)
        let restoredGrant = try XCTUnwrap(restored.workspace)
        let restoredResult = try await runtime.call(.init(callID: UUID().uuidString.lowercased(),
            grantID: restoredGrant.grantId, toolName: "readFile", arguments: .init(path: "value.txt")),
            requestID: restored.requestID)
        XCTAssertTrue(restoredResult.success)
        XCTAssertTrue(restoredResult.output.contains("project A only"))
        XCTAssertFalse(restoredResult.output.contains("project B only"))
        await runtime.complete(requestID: restored.requestID)
        try await wait { !chat.isRunning && library.canStartRun(threadID: threadA.id) }

        // A direct send in the exact actor turn after adoption must not capture
        // workspace=nil. The command route agrees, and the draft survives.
        let selectedA = try XCTUnwrap(owner.selection)
        let chatAccess = workspace.agentAccess(for: chatID)
        chatAccess.disconnect() // Exercise fresh adoption.
        chatAccess.adoptSelectedFolder(url: a, selection: selectedA, chatMode: .askForApproval,
                                       capabilities: .readWriteCommands, isCurrent: { true })
        workspace.focus(chatID)
        chat.draft = "Read value.txt"
        XCTAssertTrue(workspace.isPreparingChatProjectAccess(paneID: chatID))
        XCTAssertFalse(workspace.canSendFocusedChat)
        XCTAssertFalse(chat.send())
        XCTAssertEqual(chat.draft, "Read value.txt")
        XCTAssertEqual(chat.errorMessage, NativeRuntimeError.projectAccessPreparing.errorDescription)
        try await wait { !chatAccess.isPreparingReadAccess(for: selectedA) }
        XCTAssertTrue(workspace.canSendFocusedChat)
        XCTAssertTrue(chat.send())
        let matching = try await runtime.request(number: 2)
        let grant = try XCTUnwrap(matching.workspace)
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: grant.grantId,
            toolName: "readFile", arguments: .init(path: "value.txt"))
        let result = try await runtime.call(call, requestID: matching.requestID)
        XCTAssertTrue(result.success); XCTAssertTrue(result.output.contains("project A only"))
        XCTAssertFalse(result.output.contains("project B only"))
        let fence = try XCTUnwrap(result.publicationFence)
        XCTAssertTrue(fence.authorize(grantID: grant.grantId))
        // Navigation presents B while the exact A producer and selected project
        // remain live. B waits for its own folder rather than sending without its tools.
        workspace.selectChat(threadID: threadB.id)
        try await wait { workspace.focusedChatThreadID == threadB.id }
        let bPresentation = try XCTUnwrap(workspace.chatStore(for: chatID))
        XCTAssertFalse(bPresentation === chat)
        XCTAssertEqual(chat.selectedThreadID, threadA.id)
        XCTAssertTrue(chat.isRunning)
        XCTAssertEqual(owner.selection, selectedA)
        XCTAssertFalse(workspace.chatProjectMatchesSelection(paneID: chatID))
        XCTAssertTrue(fence.authorize(grantID: grant.grantId))
        let background = try await runtime.call(.init(callID: UUID().uuidString.lowercased(),
            grantID: grant.grantId, toolName: "readFile", arguments: .init(path: "value.txt")),
            requestID: matching.requestID)
        XCTAssertTrue(background.success)
        XCTAssertTrue(background.output.contains("project A only"))
        XCTAssertFalse(background.output.contains("project B only"))
        bPresentation.draft = "B must not receive A's tools"
        XCTAssertFalse(workspace.canSendFocusedChat)
        XCTAssertFalse(bPresentation.send())
        XCTAssertEqual(bPresentation.draft, "B must not receive A's tools")
        XCTAssertTrue(chat.isRunning)

        await runtime.complete(requestID: matching.requestID)
        try await wait { !chat.isRunning && library.canStartRun(threadID: threadA.id) &&
            library.canStartRun(threadID: threadB.id) }
        XCTAssertFalse(fence.authorize(grantID: grant.grantId))
        let stale = try await runtime.call(call, requestID: matching.requestID)
        XCTAssertFalse(stale.success); XCTAssertFalse(stale.output.contains("project A only"))
        XCTAssertEqual(owner.selection, selectedA, "Finishing A does not silently retarget the selected project")
        workspace.selectChat(threadID: threadB.id) // Explicit reselect now restores B.
        try await wait { workspace.chatProjectMatchesSelection(paneID: chatID) && owner.selection != selectedA }
        XCTAssertFalse(fence.authorize(grantID: grant.grantId))

        let selectedB = try XCTUnwrap(owner.selection)
        try await wait { workspace.agentAccess(for: chatID).isEnabled(for: selectedB) }
        let activeB = try XCTUnwrap(workspace.chatStore(for: chatID))
        XCTAssertTrue(activeB.send())
        let next = try await runtime.request(number: 3)
        let grantB = try XCTUnwrap(next.workspace?.grantId)
        XCTAssertNotEqual(grantB, grant.grantId)
        let resultB = try await runtime.call(.init(callID: UUID().uuidString.lowercased(), grantID: grantB,
            toolName: "readFile", arguments: .init(path: "value.txt")), requestID: next.requestID)
        XCTAssertTrue(resultB.success && resultB.output.contains("project B only"))
        await runtime.complete(requestID: next.requestID)
        try await wait { library.canStartRun(threadID: threadB.id) }

        workspace.selectChat(threadID: unassigned.id)
        try await wait { workspace.focusedChatThreadID == unassigned.id }
        let unassignedPresentation = try XCTUnwrap(workspace.chatStore(for: chatID))
        unassignedPresentation.draft = "Ask without a project"
        XCTAssertTrue(unassignedPresentation.send())
        let unassignedRequest = try await runtime.request(number: 4)
        XCTAssertNil(unassignedRequest.workspace)
        let hasHandler = await runtime.hasHandler(requestID: unassignedRequest.requestID)
        XCTAssertFalse(hasHandler)
        await runtime.complete(requestID: unassignedRequest.requestID)
        try await wait { library.canStartRun(threadID: unassigned.id) }

        let missingURL = root.appendingPathComponent("not-approved")
        let missingReference = try XCTUnwrap(NativeChatProjectReference.forFolder(missingURL, displayName: "Missing"))
        let missing = try await library.createThread(project: missingReference)
        workspace.selectChat(threadID: missing.id)
        try await wait { workspace.focusedChatThreadID == missing.id }
        XCTAssertFalse(workspace.chatProjectMatchesSelection(paneID: chatID))
        XCTAssertTrue(owner.errorMessage?.contains("Reconnect Missing") == true)
        XCTAssertFalse(workspace.agentAccess.isEnabled(for: owner.selection))
        _ = await workspace.finishNativeClose()?.value
    }

    func testSceneReopensRememberedFolderWithoutChatAndHonorsLaterSessionOnlySelection() async throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let folder = try fixture.makeDirectory("SceneProject")
        let profile = SelectedProjectProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let layouts = WorkspacePresentationMemoryStorage()
        let grantDirectory = fixture.root.appendingPathComponent("grants", isDirectory: true)

        func launch() async -> (WorkspaceStore, ProjectWindowStore, WorkspacePresentationSession) {
            let coordinator = WorkspacePresentationCoordinator(ownerID: profile.owner, storage: layouts)
            await coordinator.load()
            let session = coordinator.claim(sceneID: nil)
            let workspace = WorkspaceStore(presentationSession: session)
            workspace.bindChatLibrary(library)
            let budget = ProjectResourceBudget()
            let access = ProjectAccessService(storage: ProjectGrantStorage(rootURL: grantDirectory, budget: budget),
                budget: budget, profileID: profile.owner)
            let owner = ProjectWindowStore(access: access,
                reader: RecoveryReaderStub(label: "scene-reopen", gates: RecoveryTestGates()), budget: budget)
            workspace.projects = owner
            return (workspace, owner, session)
        }

        let (first, initial, firstSession) = await launch()
        let pick = try XCTUnwrap(initial.chooseFolder())
        initial.pickerCompleted(.success([folder]), request: pick)
        initial.confirmConsent()
        await initial.waitForOpening()
        let original = try XCTUnwrap(initial.selection)
        first.retryPresentationSave()
        let saved = await firstSession.flush()
        XCTAssertTrue(saved)
        _ = await first.finishNativeClose()?.value

        let (second, reopened, secondSession) = await launch()
        try await wait { reopened.selection != nil && reopened.phase == .idle || reopened.errorMessage != nil }
        let restored = try XCTUnwrap(reopened.selection, reopened.errorMessage ?? "")
        XCTAssertEqual(restored.grantID, original.grantID)
        XCTAssertEqual(restored.rootIdentity, original.rootIdentity)
        XCTAssertTrue(restored.allowsAgentReading)
        XCTAssertEqual(second.recentChats.count, 0)
        XCTAssertFalse(reopened.isChoosingFolder)
        let next = try XCTUnwrap(reopened.chooseFolder())
        reopened.pickerCompleted(.success([folder]), request: next)
        reopened.rememberAccess = false
        reopened.confirmConsent()
        await reopened.waitForOpening()
        XCTAssertEqual(reopened.selection?.persistence, .sessionOnly)
        second.retryPresentationSave()
        let savedOnce = await secondSession.flush()
        XCTAssertTrue(savedOnce)
        _ = await second.finishNativeClose()?.value

        let (third, fresh, thirdSession) = await launch()
        XCTAssertEqual(thirdSession.initialPresentation?.projectSelection, .sessionOnly)
        XCTAssertNil(fresh.selection)
        XCTAssertFalse(fresh.isRestoringProject)
        _ = await third.finishNativeClose()?.value
    }

    private func wait(file: StaticString = #filePath, line: UInt = #line,
                      _ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<300 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Timed out waiting for workspace state", file: file, line: line)
        throw NativeRuntimeError.timedOut
    }
}

private actor SelectedProjectProfile: NativeDeviceProfileProviding {
    nonisolated let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(owner: LocalProfileID = LocalProfileID()) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1; return try NativeChatMutationID(sequence: sequence)
    }
}

/// Reuses the established metadata fixture, substituting the actual disposable
/// root identity. Agent reads still go through the real newly granted host.
actor SelectedProjectMetadataAccess: ProjectAccessServing {
    let base: RecoveryAccessStub
    private var rememberedProjects: [String: (url: URL, allowsAgentReading: Bool)] = [:]
    private var projectURLs: [ProjectGrantID: URL] = [:]
    private var selected: [UUID: ProjectSelectionContext] = [:]
    init(gates: RecoveryTestGates) { base = RecoveryAccessStub(gates: gates) }
    func loadProfile() async throws -> LocalProfileID { try await base.loadProfile() }
    func rememberedGrants() async throws -> [ProjectGrantRecord] { [] }
    func prepareSelection(pickerURL: URL, windowID: UUID, requestID: UUID, persistence: ProjectGrantPersistence) async throws -> ProjectSelectionContext {
        let prior = try await base.prepareSelection(pickerURL: pickerURL, windowID: windowID, requestID: requestID, persistence: persistence)
        let descriptor = try AgentWorkspaceRoot.openAbsoluteDirectory(pickerURL.path)
        let context = ProjectSelectionContext(requestID: prior.requestID, windowID: prior.windowID, profileID: prior.profileID,
            grantID: prior.grantID, grantRevision: prior.grantRevision,
            rootIdentity: try ProjectDescriptorIdentity.read(descriptor.value).fileIdentity,
            displayName: pickerURL.lastPathComponent,
            persistence: persistence.isRemembered ? .remembered : .sessionOnly,
            allowsAgentReading: persistence.remembersAgentReading)
        if persistence.isRemembered,
           let reference = NativeChatProjectReference.forFolder(pickerURL, displayName: pickerURL.lastPathComponent) {
            rememberedProjects[reference.key] = (pickerURL, context.allowsAgentReading)
        }
        projectURLs[context.grantID] = pickerURL
        return context
    }
    func prepareRememberedSelection(project: NativeChatProjectReference, grantID: ProjectGrantID?, windowID: UUID,
                                    requestID: UUID) async throws -> ProjectSelectionContext {
        guard let remembered = rememberedProjects[project.key] else { throw ProjectAccessError.grantUnavailable }
        return try await prepareSelection(pickerURL: remembered.url, windowID: windowID,
            requestID: requestID,
            persistence: remembered.allowsAgentReading ? .rememberedWithAgentReading : .remembered)
    }
    func projectURL(for selection: ProjectSelectionContext) async throws -> URL {
        guard self.selected[selection.windowID] == selection, let url = projectURLs[selection.grantID] else {
            throw ProjectAccessError.staleSelection
        }
        return url
    }
    func publishSelection(_ selection: ProjectSelectionContext) async throws -> ProjectSelectionContext {
        let published = try await base.publishSelection(selection)
        selected[published.windowID] = published
        return published
    }
    func acknowledgeSelection(_ selection: ProjectSelectionContext) async throws { try await base.acknowledgeSelection(selection) }
    func cancelSelection(requestID: UUID, windowID: UUID) async throws { try await base.cancelSelection(requestID: requestID, windowID: windowID) }
    func childLease(grantID: ProjectGrantID, windowID: UUID) async throws -> any ProjectReaderRootLease { try await base.childLease(grantID: grantID, windowID: windowID) }
    func closeWindow(_ windowID: UUID) async throws { selected[windowID] = nil; try await base.closeWindow(windowID) }
    func forget(_ prior: ProjectGrantRecord) async throws { try await base.forget(prior) }
}

private actor SelectedProjectRuntime: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var handlers: [String: NativeWorkspaceToolHandler] = [:]
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> { events(for: request, toolHandler: nil) }
    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in Task { await self.capture(request, handler: toolHandler, continuation: continuation) } }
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
        return AsyncThrowingStream { continuation in
            Task { await self.capture(request, handler: toolHandler ?? workspaceBinding?.handler, continuation: continuation) }
        }
    }
    private func capture(_ request: NativeRuntimeGenerateRequest, handler: NativeWorkspaceToolHandler?, continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request); handlers[request.requestID] = handler; streams[request.requestID] = continuation
        continuation.yield(.accepted)
    }
    func request(number: Int) async throws -> NativeRuntimeGenerateRequest {
        for _ in 0..<300 { if requests.count >= number { return requests[number - 1] }; try await Task.sleep(for: .milliseconds(10)) }
        throw NativeRuntimeError.timedOut
    }
    func hasHandler(requestID: String) -> Bool { handlers[requestID] != nil }
    func call(_ call: NativeWorkspaceToolCall, requestID: String) async throws -> NativeWorkspaceToolResult {
        guard let handler = handlers[requestID] else { throw NativeRuntimeError.unsafeCapabilities }
        return await handler(call, .unmanaged)
    }
    func complete(requestID: String) {
        streams[requestID]?.yield(.completed(text: "Finished reading.", finishReason: "stop", usage: nil))
        streams.removeValue(forKey: requestID)?.finish()
    }
    func cancel(requestID: String) { streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled) }
}
