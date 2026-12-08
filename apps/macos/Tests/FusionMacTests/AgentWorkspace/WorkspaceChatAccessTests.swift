import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceChatAccessTests: XCTestCase {
    func test75EProjectWindowInvalidationKeepsOtherRootsAndUsesExactReadFallback() async throws {
        let firstURL = try fixture(), secondURL = try fixture()
        defer {
            try? FileManager.default.trashItem(at: firstURL, resultingItemURL: nil)
            try? FileManager.default.trashItem(at: secondURL, resultingItemURL: nil)
        }
        let grants = WorkspaceChatAccess(approvalSettings: nil)
        let reader = NativeAgentWorkspaceAccessStore()
        let firstHost = try NativeAgentWorkspaceHost(rootURL: firstURL, allowsEditing: true)
        let secondHost = try NativeAgentWorkspaceHost(rootURL: secondURL, allowsEditing: true)
        let firstSelection = selection(firstHost), secondSelection = selection(secondHost)
        let firstKey = NativeChatModelSelectionKey(ownerID: firstSelection.profileID, threadID: UUID())
        let secondKey = NativeChatModelSelectionKey(ownerID: secondSelection.profileID, threadID: UUID())
        let first = grants.session(for: firstKey), second = grants.session(for: secondKey)
        await first.replaceHost(firstHost, selection: firstSelection)
        await second.replaceHost(secondHost, selection: secondSelection)
        let captured = try XCTUnwrap(second.binding(selection: secondSelection, isCurrent: { true }))
        let readHost = try NativeAgentWorkspaceHost(rootURL: secondURL)
        await reader.replaceHost(readHost, selection: secondSelection)
        let untouched = NativeChatModelSelectionKey(ownerID: secondSelection.profileID, threadID: UUID())
        XCTAssertTrue(grants.access(for: untouched, fallback: reader) === reader)
        grants.disconnect(windowID: firstSelection.windowID)
        XCTAssertFalse(first.isEnabled(for: firstSelection))
        XCTAssertTrue(second.isEnabled(for: secondSelection))
        XCTAssertTrue(captured.publicationFence.authorize(grantID: captured.configuration.grantId))
        XCTAssertTrue(grants.access(for: secondKey, fallback: reader) === second)
        grants.disconnect(untouched)
        XCTAssertFalse(grants.access(for: untouched, fallback: reader).isEnabled(for: secondSelection),
                       "Explicit disconnect never borrows another fallback")
        grants.disconnectAll()
        reader.disconnect()
    }

    func testSharedModeChangeUpdatesOnlyTheSameChatInBothWindows() {
        let preferences = NativeChatApprovalPreferences()
        let first = WorkspaceStore(chatApprovalPreferences: preferences)
        let second = WorkspaceStore(chatApprovalPreferences: preferences)
        let owner = LocalProfileID()
        let thread = UUID()
        let key = NativeChatModelSelectionKey(ownerID: owner, threadID: thread)
        let otherThread = NativeChatModelSelectionKey(ownerID: owner, threadID: UUID())
        let otherOwner = NativeChatModelSelectionKey(ownerID: LocalProfileID(), threadID: thread)
        preferences.confirmFullAccess(for: key)
        let firstSession = first.chatAccess.session(for: key)
        let secondSession = second.chatAccess.session(for: key)
        let unrelated = [otherThread, otherOwner].map { key in
            preferences.confirmFullAccess(for: key)
            let session = second.chatAccess.session(for: key)
            session.selectChatApprovalMode(.fullAccess)
            return session
        }
        firstSession.selectChatApprovalMode(.fullAccess)
        secondSession.selectChatApprovalMode(.fullAccess)

        preferences.select(.askForApproval, for: key)

        XCTAssertEqual(firstSession.approvalMode, .askForApproval)
        XCTAssertEqual(secondSession.approvalMode, .askForApproval)
        XCTAssertEqual(unrelated.map(\.approvalMode), [.fullAccess, .fullAccess])
    }

    func testModelAndConfiguredProviderChangesRetainOnlyOwningChatsCapabilities() async throws {
        let f = try await PerChatSelectionFixture.make()
        let workspace = WorkspaceStore()
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        workspace.bindChatModels(f.selection, local: f.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(f.library)
        try f.selection.initializeLibrary(f.library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: f.a)
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let selected = selection(host)
        let commands = try NativeAgentCommandHost(rootURL: root, grantID: host.grantID)
        let access = workspace.chatAccess.session(for: f.key(f.a))
        await access.replaceHost(host, selection: selected, commands: commands)
        let captured = try XCTUnwrap(access.binding(selection: selected, isCurrent: { true }))
        let oldConfiguration = try workspace.currentChatConfiguration(paneID: paneID)

        try f.selection.updateCatalog([.init(id: "model-b", displayName: "Model B")], for: .litellm,
                                      routeID: f.local.catalogRouteID(for: .litellm))
        try f.selection.selectModel("model-b", local: f.local, chat: f.key(f.a))
        XCTAssertEqual(try workspace.currentChatConfiguration(paneID: paneID).provider.modelId, "model-b")
        XCTAssertEqual(oldConfiguration.provider.modelId, "model-a")
        XCTAssertTrue(workspace.agentAccess(for: paneID) === access)
        XCTAssertTrue(access.allowsEditing); XCTAssertTrue(access.allowsCommands)

        try await f.local.save(kind: .ollama, baseURL: "http://127.0.0.1:31032", modelID: "other-model",
                               apiKeyUpdate: .unchanged)
        try f.selection.selectProvider(.ollama, for: f.key(f.a))
        XCTAssertEqual(try workspace.currentChatConfiguration(paneID: paneID).provider.kind, .ollama)
        XCTAssertTrue(workspace.agentAccess(for: paneID) === access)
        XCTAssertEqual(try access.binding(selection: selected, isCurrent: { true })?.configuration.grantId,
                       captured.configuration.grantId)
        let result = await read(captured)
        XCTAssertTrue(result.success)

        chat.select(threadID: f.b)
        XCTAssertTrue(workspace.agentAccess(for: paneID) === workspace.chatAccess.projectReads)
        XCTAssertFalse(workspace.agentAccess(for: paneID).allowsEditing)
        XCTAssertFalse(workspace.agentAccess(for: paneID).allowsCommands)
        chat.select(threadID: f.a)
        XCTAssertTrue(workspace.agentAccess(for: paneID) === access)
        workspace.chatAccess.disconnectAll()
    }

    func testReadConsentDoesNotUpgradeSiblingBranchOwnerOrRestart() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let grants = WorkspaceChatAccess(approvalSettings: nil)
        let owner = LocalProfileID(), thread = UUID()
        let a = NativeChatModelSelectionKey(ownerID: owner, threadID: thread)
        let sibling = NativeChatModelSelectionKey(ownerID: owner, threadID: UUID())
        let otherOwner = NativeChatModelSelectionKey(ownerID: LocalProfileID(), threadID: thread)
        let reader = try NativeAgentWorkspaceHost(rootURL: root)
        let selected = selection(reader)
        await grants.projectReads.replaceHost(reader, selection: selected)
        let writer = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let access = grants.session(for: a)
        await access.replaceHost(writer, selection: selected)
        let captured = try XCTUnwrap(access.binding(selection: selected, isCurrent: { true }))
        for key in [sibling, otherOwner] {
            XCTAssertTrue(grants.access(for: key) === grants.projectReads)
            XCTAssertFalse(grants.access(for: key).allowsEditing)
            XCTAssertEqual(try grants.access(for: key).binding(selection: selected, isCurrent: { true })?.configuration.tools,
                           NativeAgentWorkspaceHost.advertisedToolNames)
        }
        let restarted = WorkspaceChatAccess(approvalSettings: nil)
        XCTAssertFalse(restarted.access(for: a).isEnabled(for: selected))
        grants.disconnectAll()
        XCTAssertFalse(access.isEnabled(for: selected))
        XCTAssertFalse(grants.projectReads.isEnabled(for: selected))
        let stale = await read(captured)
        XCTAssertFalse(stale.success)
    }

    func testReadAdoptionCannotReplaceAnotherChatsUpgradeAndDisconnectIsScoped() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let grants = WorkspaceChatAccess(approvalSettings: nil)
        let a = NativeChatModelSelectionKey(ownerID: LocalProfileID(), threadID: UUID())
        let writer = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let selected = selection(writer), access = grants.session(for: a)
        await access.replaceHost(writer, selection: selected)
        let captured = try XCTUnwrap(access.binding(selection: selected, isCurrent: { true }))
        grants.projectReads.adoptSelectedFolder(url: root, selection: selected, isCurrent: { true })
        for _ in 0..<200 where !grants.projectReads.isEnabled(for: selected) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(grants.projectReads.isEnabled(for: selected))
        XCTAssertTrue(access.allowsEditing)
        XCTAssertEqual(try access.binding(selection: selected, isCurrent: { true })?.configuration.grantId,
                       captured.configuration.grantId)
        grants.disconnect(a)
        XCTAssertFalse(grants.access(for: a).isEnabled(for: selected), "Disconnected chat must not fall back to shared reads")
        XCTAssertTrue(grants.projectReads.isEnabled(for: selected))
        grants.disconnectAll()
    }

    func testEveryNewSessionGetsLeaseConfigurationAndSharedReviewPolicy() {
        let settings = NativeAgentApprovalSettings()
        let grants = WorkspaceChatAccess(approvalSettings: settings)
        var configured: [ObjectIdentifier] = []
        grants.configure = { configured.append(ObjectIdentifier($0)) }
        let a = NativeChatModelSelectionKey(ownerID: LocalProfileID(), threadID: UUID())
        let first = grants.session(for: a)
        XCTAssertTrue(grants.session(for: a) === first)
        let second = grants.session(for: .init(ownerID: a.ownerID, threadID: UUID()))
        XCTAssertEqual(configured, [ObjectIdentifier(first), ObjectIdentifier(second)])
        settings.setMode(.approveForMe)
        XCTAssertEqual(first.approvalMode, .approveForMe)
        XCTAssertEqual(second.approvalMode, .approveForMe)
        XCTAssertTrue(first.approvalMode.requiresApproval(for: .command))
        XCTAssertFalse(first.allowsEditing); XCTAssertFalse(second.allowsCommands)
    }

    func testUnfinishedPermissionChoicePreservesReadsButExplicitDisconnectDoesNot() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let grants = WorkspaceChatAccess(approvalSettings: nil)
        let key = NativeChatModelSelectionKey(ownerID: LocalProfileID(), threadID: UUID())
        let host = try NativeAgentWorkspaceHost(rootURL: root), selected = selection(host)
        await grants.projectReads.replaceHost(host, selection: selected)
        _ = grants.session(for: key) // Picker failed or cancelled before host publication.
        XCTAssertTrue(grants.access(for: key) === grants.projectReads)
        XCTAssertTrue(grants.access(for: key).isEnabled(for: selected))
        grants.disconnect(key)
        XCTAssertFalse(grants.access(for: key).isEnabled(for: selected))
        XCTAssertTrue(grants.projectReads.isEnabled(for: selected))
        grants.disconnectAll()
    }

    func testWorkspaceConfiguresExistingAndFutureStoresAndLibraryReplacementRevokesThem() async throws {
        let f = try await PerChatSelectionFixture.make()
        let workspace = WorkspaceStore()
        workspace.bindChatLibrary(f.library)
        let first = workspace.chatAccess.session(for: f.key(f.a))
        workspace.configureAgentLeases(mutation: { _, _ in throw NativeAgentEditorMutationError.busy },
                                       command: { _ in throw NativeAgentEditorMutationError.busy })
        let second = workspace.chatAccess.session(for: f.key(f.b))
        for store in [workspace.chatAccess.projectReads, first, second] {
            XCTAssertNotNil(store.acquireMutationLease)
            XCTAssertNotNil(store.acquireCommandLease)
        }
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true), selected = selection(host)
        await first.replaceHost(host, selection: selected)
        let captured = try XCTUnwrap(first.binding(selection: selected, isCurrent: { true }))
        let replacement = NativeChatLibraryService(ownerID: f.library.ownerID, profile: ChatCleanupTestProfile(f.library.ownerID),
            storage: NativeChatThreadMemoryStorage())
        await replacement.load()
        let replacementThread = try await replacement.createThread()
        XCTAssertEqual(replacement.ownerID, f.library.ownerID)
        XCTAssertTrue(replacement !== f.library)
        XCTAssertEqual(replacement.state, .ready)
        workspace.bindChatLibrary(replacement)
        XCTAssertEqual(workspace.recentChats.map(\.id), [replacementThread.id],
                       "The same-owner replacement must be accepted before checking revocation")
        XCTAssertFalse(first.isEnabled(for: selected))
        XCTAssertFalse(workspace.chatAccess.access(for: f.key(f.a)).allowsEditing)
        let stale = await read(captured)
        XCTAssertFalse(stale.success)
    }

    func testConcurrentReviewsRemainBoundToTheirExactChatStore() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let workspace = WorkspaceStore()
        workspace.configureAgentLeases(mutation: { _, _ in throw NativeAgentEditorMutationError.busy },
                                       command: { _ in throw NativeAgentEditorMutationError.busy })
        let owner = LocalProfileID()
        let first = workspace.chatAccess.session(for: .init(ownerID: owner, threadID: UUID()))
        let second = workspace.chatAccess.session(for: .init(ownerID: owner, threadID: UUID()))
        let firstHost = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let secondHost = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let selected = selection(firstHost)
        await first.replaceHost(firstHost, selection: selected)
        await second.replaceHost(secondHost, selection: selected)
        first.requireApprovalForSession()
        second.requireApprovalForSession()
        let firstBinding = try XCTUnwrap(first.binding(selection: selected, isCurrent: { true }))
        let secondBinding = try XCTUnwrap(second.binding(selection: selected, isCurrent: { true }))
        let firstTask = Task { await firstBinding.handler(.init(callID: UUID().uuidString.lowercased(),
            grantID: firstBinding.configuration.grantId, toolName: "createFile",
            arguments: .init(path: "first.txt", text: "not approved")), .unmanaged) }
        let secondTask = Task { await secondBinding.handler(.init(callID: UUID().uuidString.lowercased(),
            grantID: secondBinding.configuration.grantId, toolName: "createFile",
            arguments: .init(path: "second.txt", text: "not approved")), .unmanaged) }
        defer {
            firstTask.cancel(); secondTask.cancel()
            first.resolveReview(approved: false); second.resolveReview(approved: false)
            workspace.chatAccess.disconnectAll()
        }
        for _ in 0..<200 where first.pendingReview == nil || second.pendingReview == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let firstID = try XCTUnwrap(first.pendingReview?.id)
        let secondID = try XCTUnwrap(second.pendingReview?.id)
        XCTAssertTrue(workspace.agentAccess === first, "Review owner wins over the focused read-only chat")
        XCTAssertTrue(workspace.hasPendingConfirmation)
        first.resolveReview(id: secondID, approved: false)
        XCTAssertEqual(second.pendingReview?.id, secondID)
        first.resolveReview(id: firstID, approved: false)
        let firstResult = await firstTask.value
        XCTAssertFalse(firstResult.success)
        XCTAssertTrue(workspace.agentAccess === second)
        // A retained first-sheet dismissal cannot resolve the second review.
        first.resolveReview(id: firstID, approved: false)
        XCTAssertEqual(second.pendingReview?.id, secondID)
        second.resolveReview(id: secondID, approved: false)
        let secondResult = await secondTask.value
        XCTAssertFalse(secondResult.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("first.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("second.txt").path))
    }

    private func fixture() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("FusionChatAccess-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Data("fixture".utf8).write(to: url.appendingPathComponent("value.txt"))
        return url
    }
    private func selection(_ host: NativeAgentWorkspaceHost) -> ProjectSelectionContext {
        .init(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(),
              grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
    }
    private func read(_ binding: NativeWorkspaceRunBinding) async -> NativeWorkspaceToolResult {
        await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: binding.configuration.grantId,
            toolName: "readFile", arguments: .init(path: "value.txt")), .unmanaged)
    }
}
