import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// Real folders, saved access and chat files under /private/tmp. Synthetic data only.
@MainActor final class WorkspaceProjectRemovalTests: XCTestCase {
    func testRemovingKeepsTheFolderAndOpeningItAgainBringsTheChatsBack() async throws {
        let f = try await Fixture(); defer { f.remove() }
        let project = try await f.open()
        let earlier = try await f.library.createThread(project: project)
        try await f.archive(earlier.id)
        let kept = try await f.library.createThread(project: project)
        let pinned = try await f.library.createThread(project: project)
        try await f.library.setListFlag(threadID: pinned.id, revision: pinned.revision, flag: .pinned, value: true)
        let loose = try await f.library.createThread()
        let before = try f.folderContents()
        let saved = try await f.access.rememberedGrants()
        XCTAssertEqual(saved.count, 1)

        f.workspace.requestProjectRemoval(project)
        let question = try XCTUnwrap(f.workspace.pendingProjectRemoval)
        XCTAssertTrue(f.workspace.isConfirmingProjectRemoval)
        XCTAssertEqual(question.title, "Remove “Sample”?")
        XCTAssertEqual(question.message(syncsChats: false), "This removes the Project from Fusion. The folder and its files stay where they are. Its 2 chats move to Archived. Open the same folder again to bring them back.")
        f.workspace.cancelProjectRemoval(question.id)
        XCTAssertEqual(f.workspace.selectedChatProject, project, "Cancel changes nothing")
        XCTAssertEqual(f.library.archivedChatIDs, [earlier.id])

        try await f.removeProject(project)
        XCTAssertNil(f.workspace.errorMessage)
        XCTAssertNil(f.workspace.projects?.errorMessage)
        XCTAssertEqual(f.library.archivedChatIDs, [earlier.id, kept.id, pinned.id])
        XCTAssertNil(f.workspace.selectedChatProject)
        XCTAssertNil(f.workspace.projects?.selection)
        XCTAssertEqual(f.workspace.recentChats.map(\.id), [loose.id])
        XCTAssertTrue(NativeChatProjectGroup.groups(threads: f.workspace.recentChats, selected: f.workspace.selectedChatProject).isEmpty)
        let remaining = try await f.access.rememberedGrants()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(try f.folderContents(), before, "The folder on disk must be untouched")

        // An archived chat stays readable without asking for the folder.
        f.workspace.showsArchivedChats = true
        f.workspace.selectChat(threadID: kept.id)
        XCTAssertEqual(f.workspace.focusedChatThreadID, kept.id)
        XCTAssertNil(f.workspace.projects?.errorMessage)
        f.workspace.showsArchivedChats = false

        let again = try await f.open()
        XCTAssertEqual(again.key, project.key)
        try await f.wait { f.library.archivedChatIDs == [earlier.id] }
        try await f.wait { f.library.sidebarOrder.order.removed.isEmpty }
        XCTAssertEqual(f.workspace.recentChats.map(\.id), [loose.id, pinned.id, kept.id])
        XCTAssertTrue(f.library.pinnedChatIDs.contains(pinned.id))
        XCTAssertEqual(try f.folderContents(), before)
    }

    func testTheQuestionNamesOtherDevicesOnlyWhenChatsSync() throws {
        let project = try XCTUnwrap(NativeChatProjectReference.forFolder(URL(fileURLWithPath: "/tmp/Sample"), displayName: "Sample"))
        let start = "This removes the Project from Fusion. The folder and its files stay where they are."
        XCTAssertEqual(ProjectRemoval(project: project, chatCount: 3).message(syncsChats: true), start +
            " Its 3 chats move to Archived. Chat sync is on, so they move to Archived on your other devices too. Open the same folder again to bring them back.")
        XCTAssertEqual(ProjectRemoval(project: project, chatCount: 1).message(syncsChats: true), start +
            " Its chat moves to Archived. Chat sync is on, so it moves to Archived on your other devices too. Open the same folder again to bring it back.")
        XCTAssertEqual(ProjectRemoval(project: project, chatCount: 0).message(syncsChats: true), start)
        XCTAssertFalse(ProjectRemoval(project: project, chatCount: 3).message(syncsChats: false).contains("sync"))
    }

    func testOtherDevicesGetTheArchiveAndTheReturn() async throws {
        let f = try await Fixture(); defer { f.remove() }
        let project = try await f.open()
        var ids: [UUID] = []
        for _ in 0..<2 { ids.append(try await f.library.createThread(project: project).id) }
        let cloud = ArchiveSyncCloud(), storage = try XCTUnwrap(f.library.chatSyncStorage)
        let session = try NativeSession(issuer: NativeIssuer("https://sync.example.invalid"), sessionId: UUID(),
            account: NativeAccount(ownerId: "removal-fixture", displayName: "Synthetic user", email: "removal@example.invalid", organizationId: nil),
            expiresAt: .now + 600, capabilities: NativeCapability.allCases, consentScopes: [.chatSync])
        let binding = NativeChatSyncCoordinator.Binding(key: session.key, profile: f.library.ownerID)
        let client = NativeChatSyncClient(grant: .init(session: session,
            accessToken: try NativeAccessToken("fna1_" + String(repeating: "q", count: 43))), transport: cloud, authorize: {}, now: { .now })
        let coordinator = NativeChatSyncCoordinator(storage: storage)
        _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
        func sync() async throws -> [String: Bool] {
            for _ in 0..<2 { _ = try await coordinator.synchronize(binding: binding, client: client) }
            try await f.library.refreshAfterChatSync(excludingUnreadable: [])
            return await cloud.chats.mapValues(\.archived)
        }
        let keys = ids.map { $0.uuidString.lowercased() }
        var seen = try await sync()
        XCTAssertEqual(seen, [keys[0]: false, keys[1]: false])
        try await f.removeProject(project)
        XCTAssertNil(f.workspace.errorMessage)
        seen = try await sync()
        XCTAssertEqual(seen, [keys[0]: true, keys[1]: true], "The other devices show them as archived")
        _ = try await f.open()
        try await f.wait { f.library.archivedChatIDs.isEmpty && f.library.sidebarOrder.order.removed.isEmpty }
        seen = try await sync()
        XCTAssertEqual(seen, [keys[0]: false, keys[1]: false], "Opening the folder brings them back there too")
        XCTAssertTrue(f.library.archivedChatIDs.isEmpty)
    }

    func testAFailureOnTheSecondOfThreeChatsKeepsTheProjectAndSurvivesARestart() async throws {
        let root = Fixture.newRoot(), owner = LocalProfileID(), profile = SidebarOrderProfile(owner)
        defer { try? FileManager.default.removeItem(at: root) }
        var project: NativeChatProjectReference!, ids: [UUID] = []
        do {
            let f = try await Fixture(root: root, owner: owner, profile: profile)
            project = try await f.open()
            for _ in 0..<3 { ids.append(try await f.library.createThread(project: project).id) }
            // The newest goes first, so the middle one is second.
            let blocked = try f.chatFolder(ids[1])
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blocked.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
            try await f.removeProject(project)
            XCTAssertEqual(f.workspace.errorMessage, "Not every chat could be moved to Archived, so “Sample” is still in Fusion. Try again.")
            XCTAssertEqual(f.library.archivedChatIDs, [ids[2]])
            let order = f.library.sidebarOrder.order
            XCTAssertNil(order.removed[project.key], "It is not removed")
            XCTAssertEqual(order.removing[project.key], [ids[2]])
            XCTAssertEqual(order.listedProjects, [project])
            let saved = try await f.access.rememberedGrants()
            XCTAssertEqual(saved.count, 1, "Its folder access is kept")
            XCTAssertEqual(f.workspace.selectedChatProject, project)
            await f.quit()
        }
        do {
            let f = try await Fixture(root: root, owner: owner, profile: profile)
            XCTAssertEqual(f.library.archivedChatIDs, [ids[2]])
            XCTAssertEqual(f.library.sidebarOrder.order.listedProjects, [project])
            // Opening one of its chats must open its folder too, as for any Project.
            f.workspace.selectChat(threadID: ids[0])
            try await f.wait { f.workspace.selectedChatProject?.key == project.key }
            XCTAssertNotNil(f.workspace.projects?.selection)
            try await f.wait { f.library.archivedChatIDs.isEmpty && f.library.sidebarOrder.order.removing.isEmpty }
            try await f.wait { f.workspace.projects?.canChooseFolder == true }
            // And the removal can be tried again.
            try await f.removeProject(project)
            XCTAssertNil(f.workspace.errorMessage)
            XCTAssertEqual(f.library.archivedChatIDs, Set(ids))
            XCTAssertEqual(Set(f.library.sidebarOrder.order.removed[project.key] ?? []), Set(ids))
            XCTAssertTrue(f.library.sidebarOrder.order.removing.isEmpty)
            await f.quit()
        }
        do {
            let f = try await Fixture(root: root, owner: owner, profile: profile)
            XCTAssertTrue(f.library.sidebarOrder.order.listedProjects.isEmpty, "A removed Project stays away after a restart")
            await f.quit()
        }
    }

    func testAProjectWithoutListedChatsOpensAgain() async throws {
        let f = try await Fixture(); defer { f.remove() }
        let project = try await f.open()
        let other = f.makeWindow()
        try await f.wait { other.projects?.canChooseFolder == true }
        XCTAssertNil(other.selectedChatProject)
        await other.openListedProject(project)?.value
        XCTAssertEqual(other.selectedChatProject?.key, project.key)
        // Without saved access the user is asked for the folder, and only that folder fits.
        let unknown = try f.otherProject()
        await other.openListedProject(unknown)?.value
        XCTAssertEqual(other.projects?.isChoosingFolder, true)
    }

    func testBusyWindowSaysWhenFolderAccessWasKept() async throws {
        let f = try await Fixture(); defer { f.remove() }
        let project = try await f.open()
        let projects = try XCTUnwrap(f.workspace.projects)
        XCTAssertNotNil(projects.chooseFolder())
        XCTAssertFalse(projects.canChooseFolder)
        await projects.forgetAccess(to: project)
        XCTAssertEqual(projects.errorMessage, "“Sample” was removed, but its saved folder access could not be forgotten. Its files have not been changed.")
        let saved = try await f.access.rememberedGrants()
        XCTAssertEqual(saved.count, 1)
    }

    /// The open Project's folder icon takes the accent color.
    func testCaptureOpenProjectInAccentColors() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_SIDEBAR_CAPTURES"], path.hasPrefix("/Volumes/") else {
            throw XCTSkip("Set FUSION_SIDEBAR_CAPTURES to a private folder on a mounted volume.")
        }
        let f = try await Fixture(); defer { f.remove() }
        let project = try await f.open()
        _ = try await f.library.createThread(project: project)
        f.library.sidebarOrder.update { $0.admit(try! f.otherProject()) }
        defer { NativeAccentStore.shared.choose(.standard) }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 40, y: 40, width: 300, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let suite = "FusionOpenProject-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let updates = NativeUpdateController(feed: NativeUpdateFeed(), feedURL: nil, installedAppURL: f.root, stagingParent: f.root,
            updaterScript: nil, defaults: defaults, terminate: { XCTFail("A capture must not restart") })
        updates.stageForTesting(try NativeUpdateFeed.parse(JSONSerialization.data(withJSONObject: [
            "version": "73.1", "build": 999_999, "dmg_url": "https://example.invalid/synthetic.dmg",
            "dmg_sha256": String(repeating: "a", count: 64), "dmg_size": 1, "minimum_macos": "14.0", "release_notes": "Synthetic"])), in: f.root)
        let host = NSHostingView(rootView: SidebarView(workspace: f.workspace)
            .environment(f.library).environment(NativeConnectionStore()).environment(updates)
            .environment(NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false }))
            .environment(NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false }))
            .frame(width: 300, height: 320))
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: name)
            for accent in [NativeAccentColor.standard, .preset(.violet), .preset(.orange)] {
                NativeAccentStore.shared.choose(accent)
                try await Task.sleep(for: .milliseconds(300))
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path)
                    .appendingPathComponent("open-project-\(accent.stored ?? "standard")-\(name == .aqua ? "light" : "dark").png"))
            }
        }
    }

    func testRemovalClosesTheProjectInEveryWindow() async throws {
        let f = try await Fixture(); defer { f.remove() }
        let project = try await f.open()
        let chat = try await f.library.createThread(project: project)
        // A new window shows the latest chat and opens its Project.
        let other = f.makeWindow()
        try await f.wait { other.selectedChatProject?.key == project.key && other.projects?.canChooseFolder == true }

        try await f.removeProject(project)
        for window: WorkspaceStore in [f.workspace, other] {
            XCTAssertNil(window.selectedChatProject)
            XCTAssertNil(window.projects?.selection)
            XCTAssertEqual(window.projects?.remembered, [])
        }
        XCTAssertEqual(f.library.archivedChatIDs, [chat.id])
    }

    func testRemovalLeavesTheOpenChatAndKeepsItsDraft() async throws {
        let f = try await Fixture(); defer { f.remove() }
        let project = try await f.open()
        let chat = try await f.library.createThread(project: project)
        let other = f.makeWindow()
        var panes: [(WorkspaceStore, UUID)] = []
        for window: WorkspaceStore in [f.workspace, other] {
            window.selectChat(threadID: chat.id)
            let paneID = try XCTUnwrap(window.layout.panes.first { $0.kind == .chat }?.id)
            try await f.wait { window.chatStore(for: paneID)?.selectedThreadID == chat.id && window.projects?.canChooseFolder == true }
            panes.append((window, paneID))
        }
        f.workspace.chatStore(for: panes[0].1)?.draft = "Not sent yet"
        let focus = f.workspace.layout.focusedPaneID

        try await f.removeProject(project)
        XCTAssertNil(f.workspace.errorMessage)
        for (window, paneID) in panes {
            let shown = try XCTUnwrap(window.chatStore(for: paneID)?.selectedThreadID)
            XCTAssertNotEqual(shown, chat.id, "The removed Project's chat must not stay on screen")
            XCTAssertNil(f.library.thread(id: shown)?.project)
            XCTAssertFalse(f.library.archivedChatIDs.contains(shown))
            XCTAssertEqual(window.chatStore(for: paneID)?.draft, "", "The draft belongs to the old chat")
            XCTAssertNil(window.lostChatProjectAccess(for: try XCTUnwrap(window.chatStore(for: paneID))))
        }
        XCTAssertEqual(f.workspace.layout.focusedPaneID, focus)
        XCTAssertEqual(f.library.archivedChatIDs, [chat.id], "An empty chat with a draft is kept too")

        _ = try await f.open()
        try await f.wait { f.library.archivedChatIDs.isEmpty && f.library.sidebarOrder.order.removed.isEmpty }
        f.workspace.selectChat(threadID: chat.id)
        try await f.wait { f.workspace.chatStore(for: panes[0].1)?.selectedThreadID == chat.id }
        XCTAssertEqual(f.workspace.chatStore(for: panes[0].1)?.draft, "Not sent yet")
    }

    func testRemovalLeavesOtherChatsOnScreen() async throws {
        let f = try await Fixture(); defer { f.remove() }
        let project = try await f.open()
        _ = try await f.library.createThread(project: project)
        let loose = try await f.library.createThread()
        f.workspace.selectChat(threadID: loose.id)
        try await f.wait { f.workspace.focusedChatThreadID == loose.id }
        try await f.removeProject(project)
        XCTAssertEqual(f.workspace.focusedChatThreadID, loose.id)
        XCTAssertEqual(f.workspace.recentChats.map(\.id), [loose.id])
    }

    func testRemovalIsRefusedForAnUnsavedFileInAnyWindow() async throws {
        let f = try await Fixture(); defer { f.remove() }
        let project = try await f.open()
        let other = f.makeWindow()
        let reopened = await other.projects?.restoreProject(project)
        XCTAssertEqual(reopened, true, other.projects?.errorMessage ?? "")
        let pane = UUID()
        let editors = try XCTUnwrap(other.projects?.editors)
        _ = try editors.ensurePane(paneID: pane)
        let buffer = try editors.createUntitledDraft(paneID: pane)
        try buffer.session.replaceText("Not saved yet")
        f.expectRefusal(project, "“Sample” has an unsaved file. Save it or discard your changes, then remove the Project.")
    }

    func testRemovalIsRefusedForARunningTerminalUntilItStops() async throws {
        let f = try await Fixture(); defer { f.remove() }
        let project = try await f.open()
        let pane = f.workspace.layout.panes[0].id
        let started = await f.workspace.terminals.start(paneID: pane,
            project: .init(project: project, grantID: nil, directory: f.folder))
        XCTAssertTrue(started)
        let renderer = try XCTUnwrap(f.workspace.terminals.renderers[pane])
        try await f.wait { renderer.state == .running }
        f.expectRefusal(project, "A terminal is still running in “Sample”. Stop it, then remove the Project.")
        XCTAssertNil(f.workspace.projectRemovalRefusal(try f.otherProject()), "Another Project is not affected")
        try await renderer.session.stop(identity: renderer.identity)
        try await f.wait { renderer.state == .exited }
        XCTAssertNil(f.workspace.projectRemovalRefusal(project))
        _ = await f.workspace.terminals.finishClosedWindow()
    }

    func testRemovalIsRefusedWhileAReplyIsRunning() async throws {
        let f = try await Fixture(); defer { f.remove() }
        let project = try await f.open()
        let chat = try await f.library.createThread(project: project)
        f.workspace.selectChat(threadID: chat.id)
        let paneID = try XCTUnwrap(f.workspace.layout.panes.first { $0.kind == .chat }?.id)
        let pane = try XCTUnwrap(f.workspace.chatStore(for: paneID))
        try await f.wait { pane.selectedThreadID == chat.id && !f.workspace.isPreparingChatProjectAccess(paneID: paneID) }
        pane.draft = "Synthetic question"
        try await f.wait { f.workspace.canSubmitChat(from: paneID) }
        XCTAssertTrue(pane.send(), pane.errorMessage ?? "\(pane.state)")
        try await f.wait { f.library.hasRunningResponse(threadID: chat.id) }
        f.expectRefusal(project, "A reply is still running in “Sample”. Stop it or wait for it to finish, then remove the Project.")
        XCTAssertTrue(f.library.archivedChatIDs.isEmpty)
        pane.cancel()
        try await f.wait { f.workspace.projectRemovalRefusal(project) == nil }
        _ = await f.workspace.finishNativeClose()?.value
    }
}

@MainActor private final class Fixture {
    nonisolated static func newRoot() -> URL { URL(fileURLWithPath: "/private/tmp/fusion-project-removal-\(UUID().uuidString)") }
    let root: URL
    let folder: URL
    let access: ProjectAccessService
    let services: NativeProjectServices
    let library: NativeChatLibraryService
    private(set) var workspace: WorkspaceStore!

    init(root: URL = Fixture.newRoot(), owner: LocalProfileID = LocalProfileID(),
         profile: SidebarOrderProfile? = nil) async throws {
        self.root = root
        folder = root.appendingPathComponent("Sample")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("notes"), withIntermediateDirectories: true)
        try Data("Synthetic".utf8).write(to: folder.appendingPathComponent("README.md"))
        try Data("Second".utf8).write(to: folder.appendingPathComponent("notes/plan.txt"))
        let budget = ProjectResourceBudget()
        access = ProjectAccessService(storage: ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget),
                                      bookmarks: FolderBookmarks(), budget: budget, profileID: owner)
        _ = try await access.loadProfile()
        services = NativeProjectServices(profileID: owner, budget: budget, access: access,
            readerFactory: { _ in RecoveryReaderStub(label: "removal", gates: RecoveryTestGates()) })
        library = NativeChatLibraryService(ownerID: owner, profile: profile ?? SidebarOrderProfile(owner),
            storage: NativeChatFolderThreadStorage(rootURL: root.appendingPathComponent("library"), owner: owner),
            sidebarOrder: NativeSidebarOrderStore(fileURL: root.appendingPathComponent("sidebar/order.json")))
        await library.load()
        XCTAssertTrue(library.isReady)
        workspace = makeWindow()
    }

    func chatFolder(_ id: UUID) throws -> URL {
        let library = root.appendingPathComponent("library")
        let path = try XCTUnwrap(FileManager.default.subpathsOfDirectory(atPath: library.path)
            .first { $0.lowercased().hasSuffix(id.uuidString.lowercased()) })
        return library.appendingPathComponent(path)
    }

    func quit() async {
        _ = await workspace.finishNativeClose()?.value
        _ = await workspace.projects?.close()
        workspace = nil
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func makeWindow() -> WorkspaceStore {
        let helper = Bundle(for: WorkspaceProjectRemovalTests.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("FusionTerminalBootstrap")
        let window = WorkspaceStore(makeChatRuntime: { HoldingRuntime() },
                                    terminals: WorkspaceTerminalStore(resolveHelper: { helper }))
        window.nativeCloseIsProtected = { true }; window.nativeCompositionIsClear = { true }
        window.bindChatLibrary(library)
        window.projects = services.makeWindow()
        return window
    }

    func open() async throws -> NativeChatProjectReference {
        let projects = try XCTUnwrap(workspace.projects)
        projects.pickerCompleted(.success([folder]), request: try XCTUnwrap(projects.chooseFolder()))
        projects.rememberAccess = true
        projects.confirmConsent()
        await projects.waitForOpening()
        return try XCTUnwrap(workspace.selectedChatProject, projects.errorMessage ?? "The Project did not open")
    }

    func otherProject() throws -> NativeChatProjectReference {
        try XCTUnwrap(.forFolder(root.appendingPathComponent("Other"), displayName: "Other"))
    }

    func archive(_ id: UUID) async throws {
        try await library.setListFlag(threadID: id, revision: try XCTUnwrap(library.thread(id: id)?.revision), flag: .archived, value: true)
    }

    func removeProject(_ project: NativeChatProjectReference) async throws {
        workspace.requestProjectRemoval(project)
        let question = try XCTUnwrap(workspace.pendingProjectRemoval, workspace.errorMessage ?? "No question")
        await workspace.confirmProjectRemoval(question.id)?.value
    }

    func expectRefusal(_ project: NativeChatProjectReference, _ reason: String, line: UInt = #line) {
        workspace.errorMessage = nil
        workspace.requestProjectRemoval(project)
        XCTAssertNil(workspace.pendingProjectRemoval, line: line)
        XCTAssertEqual(workspace.errorMessage, reason, line: line)
    }

    /// Path, contents and change time of everything in the folder, and the folder itself.
    func folderContents() throws -> [String] {
        let paths = [""] + (try FileManager.default.subpathsOfDirectory(atPath: folder.path)).sorted()
        return try paths.map { path in
            let url = folder.appendingPathComponent(path)
            let info = try FileManager.default.attributesOfItem(atPath: url.path)
            return "\(path)|\(info[.systemFileNumber] ?? "")|\(info[.modificationDate] ?? "")|\((try? Data(contentsOf: url).base64EncodedString()) ?? "folder")"
        }
    }

    func wait(line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<800 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Timed out", line: line)
        throw CancellationError()
    }
}

private struct FolderBookmarks: SecurityScopedBookmarking {
    func start(_ url: URL) -> Bool { true }
    func stop(_ url: URL) {}
    func createReadOnly(_ url: URL) throws -> Data { Data(url.path.utf8) }
    func createReadWrite(_ url: URL) throws -> Data { Data(url.path.utf8) }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        .init(url: URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), isStale: false)
    }
}

private actor HoldingRuntime: LegacyPreparedTestRuntime {
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { stream in Task { await self.hold(stream, request.requestID) } }
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                            subscriptionBinding: NativeSubscriptionRunBinding?,
                            workspaceBinding: NativeWorkspaceRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request)
    }
    private func hold(_ stream: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation, _ id: String) {
        streams[id] = stream
        stream.yield(.accepted)
    }
    func cancel(requestID: String) { streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled) }
}

/// Applies chat changes and gives them back, like the Cloud server the iPhone and the web read.
private actor ArchiveSyncCloud: NativeHTTPTransport {
    private struct Batch: Decodable { let changes: [NativeChatSyncWrite] }
    private struct Snapshot: Encodable {
        let snapshotId = UUID(), capturedAt = 1_000, expiresAt = 901_000
        let entries: [NativeChatSyncEntry]
        let hasMore = false
        let cursor: String
    }
    private struct Feed: Encodable {
        struct Change: Encodable { let sequence: Int; let entry: NativeChatSyncEntry }
        let changes: [Change]
        let cursor: String
        let hasMore = false
    }
    private let generation = "2c3ec5bf-9236-4576-8205-e75a8850c322"
    private var entries: [NativeChatSyncEntry] = []
    private(set) var chats: [String: NativeHostedChatSyncChat] = [:]

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        let url = try XCTUnwrap(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func response<T: Encodable>(_ value: T) throws -> NativeHTTPResult {
            .init(statusCode: 200, url: url, mimeType: "application/json", data: try JSONEncoder().encode(value))
        }
        if request.httpMethod == "POST" {
            let changes = try JSONDecoder().decode(Batch.self, from: XCTUnwrap(request.httpBody)).changes
            return try response(NativeChatSyncOutcome(results: changes.map(apply)))
        }
        if query.contains(where: { $0.name == "snapshot" }) {
            return try response(Snapshot(entries: chats.values.map { .chat($0) }, cursor: "\(generation):\(entries.count)"))
        }
        let cursor = try XCTUnwrap(query.first { $0.name == "cursor" }?.value)
        let offset = try XCTUnwrap(Int(cursor.split(separator: ":").last ?? ""))
        return try response(Feed(changes: entries.enumerated().dropFirst(offset).map { .init(sequence: $0.offset + 1, entry: $0.element) },
                                 cursor: "\(generation):\(entries.count)"))
    }

    private func apply(_ change: NativeChatSyncWrite) throws -> NativeChatSyncOutcome.Result {
        guard change.kind == .write, case let .chat(write)? = change.entry else { throw NativeChatSyncError.invalidResponse }
        guard change.expectedRevision == chats[write.chatId]?.revision else {
            return .init(status: .conflict, chatId: write.chatId, messageId: nil, revision: nil,
                         currentRevision: chats[write.chatId]?.revision, code: "revision_conflict")
        }
        let revision = String(format: "%064x", entries.count + 1)
        let chat = NativeHostedChatSyncChat(chatId: write.chatId, revision: revision, title: write.title, createdAt: write.createdAt,
            updatedAt: write.updatedAt, pinned: write.pinned, archived: write.archived, summary: write.summary)
        chats[write.chatId] = chat
        entries.append(.chat(chat))
        return .init(status: .applied, chatId: write.chatId, messageId: nil, revision: revision, currentRevision: nil, code: nil)
    }
}
