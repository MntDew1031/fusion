import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceProjectToolsKeyboardRoutingTests: XCTestCase {
    private func makeWorkspace(codex suppliedCodex: NativeCodexSubscriptionStore? = nil,
                               chatGPT: NativeChatGPTConnectionStore? = nil,
                               bindModels: Bool = true) async throws -> (WorkspaceStore, PerChatSelectionFixture, ProjectWindowStore, NSWindow, URL) {
        let fixture = try await PerChatSelectionFixture.make()
        try fixture.selection.initializeLibrary(fixture.library)
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        let codex = suppliedCodex ?? NativeCodexSubscriptionStore(
            factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(
            factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        if bindModels {
            workspace.bindChatModels(fixture.selection, local: fixture.local, codex: codex, claude: claude, chatGPT: chatGPT)
        }
        workspace.bindChatLibrary(fixture.library)
        workspace.selectChat(threadID: fixture.a)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        workspace.attachSourceSaveWindow(window)
        let gates = RecoveryTestGates()
        let owner = ProjectWindowStore(access: RecoveryAccessStub(gates: gates),
            reader: RecoveryReaderStub(label: "keyboard-tools", gates: gates), budget: ProjectResourceBudget())
        workspace.projects = owner
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FusionKeyboardTools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let request = try XCTUnwrap(owner.chooseFolder())
        owner.pickerCompleted(.success([root]), request: request)
        owner.confirmConsent()
        await owner.waitForOpening()
        XCTAssertNotNil(owner.selection)
        return (workspace, fixture, owner, window, root)
    }

    func testFocusedLocalCommandUsesExistingPickerAdmissionWithoutGrantingOnOpen() async throws {
        let (workspace, fixture, owner, window, root) = try await makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root); window.close() }
        let paneID = workspace.layout.focusedPaneID
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        let revision = fixture.selection.choices(for: fixture.key(fixture.a))?.revision
        var captured: (@MainActor () -> Bool)?
        var invocations = 0
        workspace.projectToolsPickerOverride = { editing, commands, current in
            XCTAssertTrue(editing)
            XCTAssertTrue(commands)
            XCTAssertTrue(current())
            invocations += 1
            captured = current
        }
        XCTAssertTrue(workspace.canOpenFocusedProjectTools)
        workspace.requestFocusedProjectTools()
        XCTAssertEqual(invocations, 1)
        let originalConsent = try XCTUnwrap(captured)
        XCTAssertTrue(originalConsent())
        XCTAssertFalse(workspace.chatAccess.session(for: fixture.key(fixture.a)).isEnabled(for: owner.selection))
        XCTAssertEqual(fixture.selection.choices(for: fixture.key(fixture.a))?.revision, revision)

        workspace.add(.chat)
        let siblingID = workspace.layout.focusedPaneID
        XCTAssertNotEqual(siblingID, paneID)
        let sibling = try XCTUnwrap(workspace.chatStore(for: siblingID))
        sibling.select(threadID: fixture.b)
        XCTAssertFalse(originalConsent())
        XCTAssertEqual(invocations, 1, "Focus change must not automatically reopen consent")
        XCTAssertTrue(workspace.canOpenFocusedProjectTools)
        workspace.requestFocusedProjectTools()
        XCTAssertEqual(invocations, 2, "An explicit command in an eligible sibling opens its own consent")
        let siblingConsent = try XCTUnwrap(captured)
        XCTAssertTrue(siblingConsent())
        XCTAssertFalse(originalConsent())
        XCTAssertFalse(workspace.chatAccess.session(for: fixture.key(fixture.b)).isEnabled(for: owner.selection))
        workspace.focus(paneID)
        XCTAssertTrue(chat.selectedThreadID == fixture.a)
        XCTAssertFalse(originalConsent(), "Returning focus does not revive original pending consent")
        XCTAssertFalse(siblingConsent(), "The sibling consent cannot transfer to the original pane")
        _ = await workspace.finishNativeClose()?.value
    }

    func testPendingModelRevisionAndUnsupportedAccountRefuseCommand() async throws {
        let (workspace, fixture, owner, window, root) = try await makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root); window.close() }
        var captured: (@MainActor () -> Bool)?
        var invocations = 0
        workspace.projectToolsPickerOverride = { _, _, current in captured = current; invocations += 1 }
        workspace.requestFocusedProjectTools()
        XCTAssertEqual(invocations, 1)
        XCTAssertTrue(try XCTUnwrap(captured)())
        try fixture.selection.setContextLimit("65536", for: fixture.key(fixture.a))
        XCTAssertFalse(try XCTUnwrap(captured)(), "A choice revision change invalidates pending consent")

        try fixture.selection.selectProvider(.codex, for: fixture.key(fixture.a))
        XCTAssertFalse(workspace.canOpenFocusedProjectTools,
                       "Disconnected selected Codex cannot borrow local command capability")
        workspace.requestFocusedProjectTools()
        XCTAssertEqual(invocations, 1)
        XCTAssertFalse(workspace.chatAccess.session(for: fixture.key(fixture.a)).isEnabled(for: owner.selection))
        _ = await workspace.finishNativeClose()?.value
    }

    func testCompositionAndProjectChangeInvalidateKeyboardConsent() async throws {
        let (workspace, _, owner, window, root) = try await makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root); window.close() }
        var captured: (@MainActor () -> Bool)?
        workspace.projectToolsPickerOverride = { _, _, current in captured = current }
        workspace.nativeCompositionIsClear = { false }
        XCTAssertFalse(workspace.canOpenFocusedProjectTools)
        workspace.requestFocusedProjectTools()
        XCTAssertNil(captured)
        workspace.nativeCompositionIsClear = { true }
        workspace.requestFocusedProjectTools()
        XCTAssertTrue(try XCTUnwrap(captured)())
        workspace.nativeCompositionIsClear = { false }
        XCTAssertFalse(try XCTUnwrap(captured)(), "Composition beginning during consent refuses consumption")
        workspace.nativeCompositionIsClear = { true }
        workspace.quickOpen.isPresented = true
        XCTAssertFalse(try XCTUnwrap(captured)())
        workspace.quickOpen.isPresented = false
        workspace.projects = ProjectWindowStore(access: RecoveryAccessStub(gates: RecoveryTestGates()),
            reader: RecoveryReaderStub(label: "replacement", gates: RecoveryTestGates()), budget: ProjectResourceBudget())
        let replacement = try XCTUnwrap(workspace.projects)
        XCTAssertFalse(try XCTUnwrap(captured)())
        XCTAssertFalse(workspace.canOpenFocusedProjectTools)
        workspace.projects = owner
        XCTAssertFalse(try XCTUnwrap(captured)(), "Returning to the old project owner cannot revive consent")
        await replacement.close()
        _ = await workspace.finishNativeClose()?.value
    }

    func testUnboundMetadataRefusesEntryAndDoesNotInferLocalCapability() async throws {
        let (workspace, _, _, window, root) = try await makeWorkspace(bindModels: false)
        defer { try? FileManager.default.removeItem(at: root); window.close() }
        workspace.projectToolsPickerOverride = { _, _, _ in XCTFail("Unbound metadata opened consent") }
        XCTAssertEqual(workspace.projectToolPresentation(paneID: workspace.layout.focusedPaneID), .textOnly)
        XCTAssertFalse(workspace.canOpenFocusedProjectTools)
        workspace.requestFocusedProjectTools()
        _ = await workspace.finishNativeClose()?.value
    }

    func testModalThreadAndPresentationTransitionsRefuseStaleConsent() async throws {
        let (workspace, fixture, _, window, root) = try await makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root); window.close() }
        let paneID = workspace.layout.focusedPaneID
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        var captured: (@MainActor () -> Bool)?
        var invocations = 0
        workspace.projectToolsPickerOverride = { _, _, current in captured = current; invocations += 1 }
        workspace.requestFocusedProjectTools()
        let first = try XCTUnwrap(captured)
        workspace.requestChatRename(threadID: fixture.a)
        XCTAssertTrue(workspace.hasPendingConfirmation)
        XCTAssertFalse(first())
        XCTAssertFalse(workspace.canOpenFocusedProjectTools)
        workspace.requestFocusedProjectTools()
        XCTAssertEqual(invocations, 1)
        workspace.cancelChatRename()
        workspace.requestFocusedProjectTools()
        let beforeThreadChange = try XCTUnwrap(captured)
        chat.select(threadID: fixture.b)
        XCTAssertFalse(beforeThreadChange())
        chat.select(threadID: fixture.a)
        XCTAssertFalse(beforeThreadChange(), "Returning to the same thread must not revive consent")

        workspace.requestFocusedProjectTools()
        let beforeNavigation = try XCTUnwrap(captured)
        workspace.select(.memory)
        XCTAssertFalse(beforeNavigation())
        workspace.select(.chat)
        XCTAssertFalse(beforeNavigation(), "Returning to Chat must not revive consent")
        workspace.requestFocusedProjectTools()
        let beforeClose = try XCTUnwrap(captured)
        XCTAssertTrue(beforeClose())
        _ = await workspace.finishNativeClose()?.value
        XCTAssertFalse(beforeClose())
        XCTAssertFalse(workspace.canOpenFocusedProjectTools)
    }

    func testModelBindingReplacementInvalidatesPendingConsent() async throws {
        let (workspace, fixture, _, window, root) = try await makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root); window.close() }
        var captured: (@MainActor () -> Bool)?
        workspace.projectToolsPickerOverride = { _, _, current in captured = current }
        workspace.requestFocusedProjectTools()
        let old = try XCTUnwrap(captured)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        workspace.bindChatModels(fixture.selection, local: fixture.local, codex: codex, claude: claude)
        XCTAssertFalse(old(), "Rebinding cannot revive an old picker even with identical model choices")
        XCTAssertTrue(workspace.canOpenFocusedProjectTools)
        workspace.requestFocusedProjectTools()
        XCTAssertTrue(try XCTUnwrap(captured)())
        _ = await workspace.finishNativeClose()?.value
    }

    func testLocalEndpointChangeAndReturnCannotRevivePendingConsent() async throws {
        let (workspace, fixture, _, window, root) = try await makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root); window.close() }
        let key = fixture.key(fixture.a)
        let revision = try XCTUnwrap(fixture.selection.choices(for: key)?.revision)
        let connection = try XCTUnwrap(fixture.local.connections.first { $0.kind == .litellm })
        let firstRoute = try XCTUnwrap(fixture.local.catalogRouteID(for: .litellm))
        var captured: (@MainActor () -> Bool)?
        var invocations = 0
        workspace.projectToolsPickerOverride = { _, _, current in captured = current; invocations += 1 }
        workspace.requestFocusedProjectTools()
        let originalConsent = try XCTUnwrap(captured)
        XCTAssertTrue(originalConsent())

        try await fixture.local.save(kind: .litellm, baseURL: "http://127.0.0.1:31032/v1",
            modelID: connection.modelID, customContextLimit: connection.customContextLimit, apiKeyUpdate: .unchanged)
        XCTAssertEqual(fixture.selection.choices(for: key)?.revision, revision)
        XCTAssertNotEqual(fixture.local.catalogRouteID(for: .litellm), firstRoute)
        XCTAssertFalse(fixture.selection.routeAvailable(for: key, local: fixture.local))
        XCTAssertFalse(originalConsent())
        XCTAssertFalse(workspace.canOpenFocusedProjectTools)
        workspace.requestFocusedProjectTools()
        XCTAssertEqual(invocations, 1, "An unavailable saved endpoint must not open a new consent sheet")

        try await fixture.local.save(kind: .litellm, baseURL: connection.baseURL,
            modelID: connection.modelID, customContextLimit: connection.customContextLimit, apiKeyUpdate: .unchanged)
        XCTAssertEqual(fixture.selection.choices(for: key)?.revision, revision)
        XCTAssertTrue(fixture.selection.routeAvailable(for: key, local: fixture.local))
        XCTAssertTrue(workspace.canOpenFocusedProjectTools)
        XCTAssertFalse(originalConsent(), "Returning to endpoint A cannot revive its previous route generation")
        workspace.requestFocusedProjectTools()
        XCTAssertEqual(invocations, 2)
        XCTAssertTrue(try XCTUnwrap(captured)())
        _ = await workspace.finishNativeClose()?.value
    }

    func testSameEndpointConfigurationSaveInvalidatesPendingConsentWithoutChangingChatChoice() async throws {
        let (workspace, fixture, _, window, root) = try await makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root); window.close() }
        let key = fixture.key(fixture.a)
        let revision = try XCTUnwrap(fixture.selection.choices(for: key)?.revision)
        let connection = try XCTUnwrap(fixture.local.connections.first { $0.kind == .litellm })
        var captured: (@MainActor () -> Bool)?
        workspace.projectToolsPickerOverride = { _, _, current in captured = current }
        workspace.requestFocusedProjectTools()
        let originalConsent = try XCTUnwrap(captured)
        XCTAssertTrue(originalConsent())
        try await fixture.local.save(kind: .litellm, baseURL: connection.baseURL,
            modelID: connection.modelID, customContextLimit: 65_536, apiKeyUpdate: .unchanged)
        XCTAssertEqual(fixture.selection.choices(for: key)?.revision, revision)
        XCTAssertTrue(workspace.canOpenFocusedProjectTools)
        XCTAssertFalse(originalConsent(), "A settings save changes the route generation independently of this chat")
        workspace.requestFocusedProjectTools()
        XCTAssertTrue(try XCTUnwrap(captured)())
        _ = await workspace.finishNativeClose()?.value
    }

    func testSelectedSubscriptionCapabilitiesControlEntryAndPendingConsentWithoutDiscovery() async throws {
        for (reads, edits, commands, expected) in [
            (false, false, false, NativeChatProjectToolPresentation.textOnly),
            (true, false, false, .codexReadOnly),
            (true, true, false, .codexReviewed),
            (true, true, true, .codexReviewedCommands)
        ] {
            let account = ProjectToolsKeyboardAccount(reads: reads, edits: edits, commands: commands)
            let codex = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in
                XCTFail("Keyboard fixture opened authentication"); return false
            })
            codex.reconnectSavedAccount()
            try await waitFor { codex.isConnected && codex.hasLoadedModels && !codex.loadingModels }
            let (workspace, fixture, owner, window, root) = try await makeWorkspace(codex: codex)
            defer { try? FileManager.default.removeItem(at: root); window.close() }
            try fixture.selection.selectProvider(.codex, for: fixture.key(fixture.a))
            var captured: (@MainActor () -> Bool)?
            var count = 0
            workspace.projectToolsPickerOverride = { editing, command, current in
                XCTAssertTrue(editing && command); count += 1; captured = current
            }
            let queriesBefore = await account.modelQueries
            XCTAssertEqual(workspace.projectToolPresentation(paneID: workspace.layout.focusedPaneID), expected)
            XCTAssertEqual(workspace.canOpenFocusedProjectTools, commands)
            workspace.requestFocusedProjectTools()
            XCTAssertEqual(count, commands ? 1 : 0)
            let queriesAfter = await account.modelQueries
            XCTAssertEqual(queriesAfter, queriesBefore, "Menu validation must not discover or resolve models")
            XCTAssertFalse(workspace.chatAccess.session(for: fixture.key(fixture.a)).isEnabled(for: owner.selection))
            if commands {
                let current = try XCTUnwrap(captured)
                XCTAssertTrue(current())
                await codex.disconnect()
                XCTAssertFalse(current(), "Capability loss while consent is pending must refuse consumption")
                XCTAssertFalse(workspace.canOpenFocusedProjectTools)
            }
            _ = await workspace.finishNativeClose()?.value
            await codex.disconnect()
        }
    }

    func testMergedChatGPTProjectToolsNeverBorrowManagedAccountCapability() async throws {
        for registeredSupportsCommands in [false, true] {
            let managedAccount = ProjectToolsKeyboardAccount(reads: true, edits: true, commands: !registeredSupportsCommands)
            let registeredAccount = ProjectToolsKeyboardAccount(reads: true, edits: true, commands: registeredSupportsCommands)
            let managed = NativeCodexSubscriptionStore(factory: { managedAccount }, openBrowser: { _ in false })
            let registration = UUID(), host = "urn:uuid:" + UUID().uuidString.lowercased()
            let chatGPT = NativeChatGPTConnectionStore(backend: .init(snapshot: {
                .init(hostID: host, entry: .init(id: registration, status: .active))
            }, create: {
                XCTFail("Keyboard metadata created a registration"); throw NativeChatGPTConnectionError.unavailable
            }, account: { receivedHost, receivedID, permit in
                XCTAssertEqual(receivedHost, host); XCTAssertEqual(receivedID, registration); XCTAssertNil(permit)
                return registeredAccount
            }, signOut: { _, _ in XCTFail("Keyboard metadata signed out an account") }), openBrowser: { _ in
                XCTFail("Keyboard metadata opened authentication"); return false
            })
            managed.reconnectSavedAccount(); chatGPT.restoreOnce()
            try await waitFor {
                managed.isConnected && managed.hasLoadedModels && !managed.loadingModels &&
                    chatGPT.subscription?.hasLoadedModels == true && chatGPT.subscription?.loadingModels == false && !chatGPT.busy
            }
            let (workspace, fixture, _, window, root) = try await makeWorkspace(codex: managed, chatGPT: chatGPT)
            defer { try? FileManager.default.removeItem(at: root); window.close() }
            let key = fixture.key(fixture.a)
            try fixture.selection.selectProvider(.codex, for: key)
            var captured: (@MainActor () -> Bool)?
            var count = 0
            workspace.projectToolsPickerOverride = { _, _, current in captured = current; count += 1 }
            XCTAssertFalse(workspace.canOpenFocusedProjectTools)
            workspace.requestFocusedProjectTools()
            XCTAssertEqual(count, 0)
            try fixture.selection.promoteManagedCodexChoices(to: registration)
            XCTAssertEqual(workspace.canOpenFocusedProjectTools, registeredSupportsCommands)
            workspace.requestFocusedProjectTools()
            XCTAssertEqual(count, registeredSupportsCommands ? 1 : 0)
            if registeredSupportsCommands {
                let registeredConsent = try XCTUnwrap(captured)
                XCTAssertTrue(registeredConsent())
                await chatGPT.cancelSignIn()
                XCTAssertFalse(registeredConsent())
                XCTAssertFalse(workspace.canOpenFocusedProjectTools)
            }
            _ = await workspace.finishNativeClose()?.value
            await managed.disconnect(); await chatGPT.cancelSignIn()
        }
    }

    private func waitFor(_ predicate: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(predicate(), "Synthetic account fixture did not settle")
    }
}

private actor ProjectToolsKeyboardAccount: NativeCodexAccountConnecting {
    nonisolated let supportsWorkspaceReads: Bool
    nonisolated let supportsWorkspaceMutations: Bool
    nonisolated let supportsWorkspaceCommands: Bool
    private let pair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private var cleanup: NativeRuntimeCleanupState = .pending
    private(set) var modelQueries = 0
    init(reads: Bool, edits: Bool, commands: Bool) {
        supportsWorkspaceReads = reads; supportsWorkspaceMutations = edits; supportsWorkspaceCommands = commands
    }
    func prepare() {}
    func events() -> AsyncStream<NativeCodexAccountEvent> { pair.stream }
    func readAccount() -> NativeCodexAccountSummary? { .init(plan: "synthetic keyboard fixture") }
    func login() throws -> NativeCodexLoginChallenge { throw NativeCodexTransportError.invalidRequest }
    func cancelLogin(id: String) {}
    func models() -> [NativeCodexModel] { modelQueries += 1; return [] }
    func disconnect() -> Bool { pair.continuation.finish(); cleanup = .settled; return true }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() -> NativeRuntimeCleanupState { _ = disconnect(); return cleanup }
    func observeDisconnectCleanup() -> NativeRuntimeCleanupState { _ = disconnect(); return cleanup }
}
