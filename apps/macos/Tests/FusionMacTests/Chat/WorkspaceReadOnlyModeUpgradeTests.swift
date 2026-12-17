import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceReadOnlyModeUpgradeTests: XCTestCase {
    func test75MOpenGrantsWriteAndCommandsBeforeAnyModeChange() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.trashItem(at: f.root, resultingItemURL: nil) }
        var pickers = 0
        f.workspace.projectToolsPickerOverride = { _, _, _ in pickers += 1 }
        let initial = try binding(f).configuration
        XCTAssertTrue(initial.tools.contains("createFile"))
        XCTAssertTrue(initial.tools.contains("runCommand"))
        XCTAssertEqual(f.access.approvalMode, .askForApproval)
        f.choose(.approveForMe)
        XCTAssertEqual(f.access.approvalMode, .approveForMe)
        XCTAssertEqual(try binding(f).configuration.grantId, initial.grantId)
        XCTAssertNotEqual(try binding(f).configuration.allowsOutsidePaths, true)
        XCTAssertEqual(pickers, 0)
        _ = await f.workspace.finishNativeClose()?.value
    }

    func test75MFullAccessNeedsTheChatWarningAndUsesTheOpenFolder() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.trashItem(at: f.root, resultingItemURL: nil) }
        var pickers = 0
        f.workspace.projectToolsPickerOverride = { _, _, _ in pickers += 1 }
        f.choose(.fullAccess)
        XCTAssertNotNil(f.workspace.pendingFullAccessConfirmation)
        XCTAssertNotEqual(try binding(f).configuration.allowsOutsidePaths, true)
        f.workspace.cancelFullAccessConfirmation()
        XCTAssertEqual(f.access.approvalMode, .askForApproval)
        f.choose(.fullAccess)
        f.workspace.confirmFullAccess(try XCTUnwrap(f.workspace.pendingFullAccessConfirmation))
        f.workspace.fullAccessWarningDidDismiss(paneID: f.chat.paneID)
        try await wait { f.access.allowsCommands && f.access.approvalMode == .fullAccess }
        XCTAssertEqual(try binding(f).configuration.allowsOutsidePaths, true)
        XCTAssertEqual(pickers, 0)
        _ = await f.workspace.finishNativeClose()?.value
    }

    func test75MOpeningAllowsAnAskEditToBeDeniedAndApproved() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.trashItem(at: f.root, resultingItemURL: nil) }
        f.access.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
        let target = f.folder.appendingPathComponent("tests/x.yaml")
        for approved in [false, true] {
            let run = try binding(f)
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(),
                grantID: run.configuration.grantId, toolName: "createFile",
                arguments: .init(path: "tests/x.yaml", text: "fixture: true\n"))
            let result = Task { await run.handler(call, .unmanaged) }
            try await wait { f.access.pendingReview != nil }
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            f.access.resolveReview(id: try XCTUnwrap(f.access.pendingReview?.id), approved: approved)
            let outcome = await result.value
            XCTAssertEqual(outcome.success, approved, outcome.output)
            XCTAssertEqual(FileManager.default.fileExists(atPath: target.path), approved)
        }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "fixture: true\n")
        _ = await f.workspace.finishNativeClose()?.value
    }

    func test75MOpenProjectModesAllowPlainInProjectEditsWithoutASecondPicker() async throws {
        for mode in [NativeAgentApprovalMode.approveForMe, .fullAccess] {
            let f = try await fixture()
            defer { try? FileManager.default.trashItem(at: f.root, resultingItemURL: nil) }
            f.choose(mode)
            if mode == .fullAccess {
                f.workspace.confirmFullAccess(try XCTUnwrap(f.workspace.pendingFullAccessConfirmation))
                f.workspace.fullAccessWarningDidDismiss(paneID: f.chat.paneID)
            }
            try await wait { f.access.allowsEditing && f.access.approvalMode == mode }
            f.access.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
            let run = try binding(f)
            let result = await run.handler(.init(callID: UUID().uuidString.lowercased(),
                grantID: run.configuration.grantId, toolName: "createFile",
                arguments: .init(path: "tests/x.yaml", text: "fixture: true\n")), .unmanaged)
            XCTAssertTrue(result.success, result.output)
            XCTAssertNil(f.access.pendingReview)
            XCTAssertEqual(try String(contentsOf: f.folder.appendingPathComponent("tests/x.yaml"), encoding: .utf8),
                           "fixture: true\n")
            _ = await f.workspace.finishNativeClose()?.value
        }
    }

    private struct Fixture {
        let workspace: WorkspaceStore
        let chat: NativeChatPaneStore
        let selection: ProjectSelectionContext
        let root: URL
        let folder: URL
        @MainActor var access: NativeAgentWorkspaceAccessStore { workspace.agentAccess(for: chat.paneID) }
        @MainActor func choose(_ mode: NativeAgentApprovalMode) {
            workspace.chooseChatApprovalMode(mode, paneID: chat.paneID, threadID: chat.selectedThreadID,
                                             selectionGeneration: chat.selectionGeneration)
        }
    }

    private func binding(_ f: Fixture) throws -> NativeWorkspaceRunBinding {
        try XCTUnwrap(f.access.binding(selection: f.selection, isCurrent: { true }))
    }

    private func fixture() async throws -> Fixture {
        let root = FusionTestHomeVolume.baseDirectory
            .appendingPathComponent("Fusion75MMode-" + UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("tests"), withIntermediateDirectories: true)
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(folder, displayName: "project"))
        let thread = try await library.createThread(project: reference)
        let workspace = WorkspaceStore(agentApprovalSettings: NativeAgentApprovalSettings(defaults: nil),
            chatApprovalPreferences: NativeChatApprovalPreferences(defaults: nil))
        workspace.bindChatLibrary(library)
        let budget = ProjectResourceBudget()
        let service = ProjectAccessService(storage: ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget),
            bookmarks: WriteAccessBookmarks(), budget: budget, profileID: owner)
        let projects = ProjectWindowStore(access: service,
            reader: RecoveryReaderStub(label: "75m-modes", gates: RecoveryTestGates()), budget: budget)
        workspace.projects = projects
        projects.pickerCompleted(.success([folder]), request: try XCTUnwrap(projects.chooseFolder()))
        projects.rememberAccess = false
        projects.confirmConsent()
        await projects.waitForOpening()
        let selection = try XCTUnwrap(projects.selection, projects.errorMessage ?? "Project selection missing")
        workspace.selectChat(threadID: thread.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: workspace.layout.focusedPaneID))
        let fixture = Fixture(workspace: workspace, chat: chat, selection: selection, root: root, folder: folder)
        try await wait { chat.selectedThreadID == thread.id && fixture.access.isEnabled(for: selection) }
        return fixture
    }

    private func wait(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<240 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Project grant did not settle")
        throw NativeRuntimeError.timedOut
    }
}
