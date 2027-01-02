import AppKit
import Foundation
import FusionCore
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatPaneStoreTests: XCTestCase {

    func testM60FirstSyncKeepsOpenProjectTranscriptAndAllowsSecondReply() async throws {
        try await withM60ProjectChat { fixture in
            let first = try await finishM60Reply("First project question", with: "First project answer", in: fixture)
            let before = try await fixture.disk()
            XCTAssertEqual(before.messages.map(\.text), ["First project question", "First project answer"])

            let cloud = fixture.cloud
            await cloud.afterNextWrite {
                guard await cloud.renameFromAnotherDevice("Cloud project title") else {
                    throw NativeChatSyncError.invalidResponse
                }
            }
            _ = try await fixture.sync() // Upload the first completed turn.
            _ = try await fixture.sync() // Consume the server reply without leaving the chat.
            let after = try await fixture.disk()
            XCTAssertGreaterThan(after.chat.revision, before.chat.revision, "The first upload must have a metadata change")
            XCTAssertEqual(after.messages.map(\.messageId), before.messages.map(\.messageId))
            XCTAssertEqual(fixture.library.thread(id: fixture.id)?.title, "Cloud project title")
            assertM60Transcript(["First project question", "First project answer"], in: fixture)

            _ = try await finishM60Reply("Second project question", with: "Second project answer", in: fixture, after: first)
            let secondTurn = try await fixture.disk()
            _ = try await fixture.sync()
            let echoed = try await fixture.disk()
            XCTAssertEqual(echoed.chat.revision, secondTurn.chat.revision, "An unchanged upload echo must not write a revision")
            assertM60Transcript(["First project question", "First project answer",
                                 "Second project question", "Second project answer"], in: fixture)
        }
    }

    func testM60FirstUploadWithOnlyANewerCloudTimestampKeepsItsRevision() async throws {
        try await withM60ProjectChat { fixture in
            _ = try await finishM60Reply("Question on this Mac", with: "Answer on this Mac", in: fixture)
            let before = try await fixture.disk()
            let cloud = fixture.cloud
            await cloud.afterNextWrite { await cloud.advanceTimestampWithoutChangingMetadata() }
            _ = try await fixture.sync()
            _ = try await fixture.sync()

            let after = try await fixture.disk()
            XCTAssertEqual(after.chat.revision, before.chat.revision)
            XCTAssertEqual(after.messages, before.messages)
            assertM60Transcript(["Question on this Mac", "Answer on this Mac"], in: fixture)
        }
    }

    func testM60RemoteRenameDoesNotInterruptAnOpenReply() async throws {
        try await withM60ProjectChat { fixture in
            let first = try await finishM60Reply("An earlier question", with: "An earlier answer", in: fixture)
            _ = try await fixture.sync()

            let active = try await startM60Reply("A new question", in: fixture, after: first)
            await fixture.runtime.emit(.delta("Live answer"), requestID: active.requestID)
            try await eventually { fixture.pane.streamingResponse == "Live answer" }
            let renamed = await fixture.cloud.renameFromAnotherDevice("Renamed with a live reply")
            XCTAssertTrue(renamed)
            _ = try await fixture.sync()

            XCTAssertEqual(fixture.library.thread(id: fixture.id)?.title, "Renamed with a live reply")
            XCTAssertTrue(fixture.pane.isRunning)
            XCTAssertEqual(fixture.pane.streamingResponse, "Live answer")
            XCTAssertTrue(fixture.pane.messages.contains { $0.content == "An earlier answer" })
            await fixture.runtime.emit(.completed(text: "Live answer", finishReason: "stop", usage: nil),
                                       requestID: active.requestID)
            try await eventually { !fixture.pane.isRunning }
            assertM60Transcript(["An earlier question", "An earlier answer", "A new question", "Live answer"], in: fixture)
            let persisted = try await fixture.disk()
            XCTAssertEqual(persisted.messages.map(\.text), ["An earlier question", "An earlier answer", "A new question", "Live answer"])
        }
    }

    func testM60LegacyConflictHealsWithoutCoolingTheOpenTranscript() async throws {
        try await withM60ProjectChat { fixture in
            let first = try await finishM60Reply("Saved question", with: "Saved answer", in: fixture)
            _ = try await fixture.sync()
            let path = fixture.root.appendingPathComponent("chat-sync-v1.json")
            var journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
            var threads = try XCTUnwrap(journal["threads"] as? [String: [String: Any]])
            let key = fixture.id.uuidString.lowercased()
            var thread = try XCTUnwrap(threads[key])
            thread["conflict"] = true
            threads[key] = thread
            journal["threads"] = threads
            try JSONSerialization.data(withJSONObject: journal).write(to: path, options: .atomic)
            let restarted = NativeChatSyncCoordinator(storage: fixture.storage)
            let before = try await restarted.status(for: fixture.binding)
            XCTAssertEqual(before.conflicts, 1)
            let renamed = await fixture.cloud.renameFromAnotherDevice("Recovered project title")
            XCTAssertTrue(renamed)
            let after = try await fixture.sync(using: restarted)

            assertM60Transcript(["Saved question", "Saved answer"], in: fixture)
            XCTAssertEqual(after.conflicts, 0)
            XCTAssertEqual(fixture.library.thread(id: fixture.id)?.title, "Recovered project title")
            _ = try await finishM60Reply("After recovery", with: "Recovered answer", in: fixture, after: first)
            assertM60Transcript(["Saved question", "Saved answer", "After recovery", "Recovered answer"], in: fixture)
        }
    }

    func testM60OpeningAColdChatBetweenSyncMergeAndRefreshUsesTheNewHead() async throws {
        let files = try ChatTransferFolderFixture()
        defer { files.remove() }
        let id = UUID()
        let before = NativeChatSyncChat(chatId: id, revision: 1, title: "Saved title",
            createdAt: 1_000, updatedAt: 2_000, pinned: false, archived: false)
        let messages = [
            NativeChatSyncMessage(chatId: id, messageId: UUID(), createdAt: 1_000, role: .user, text: "Saved question"),
            NativeChatSyncMessage(chatId: id, messageId: UUID(), createdAt: 2_000, role: .assistant, text: "Saved answer")
        ]
        _ = try await files.storage.mergeSyncSnapshot(.init(chat: before, messages: messages),
            expectedLocalRevision: nil, refreshPresentation: false)
        let library = files.service()
        await library.load()
        XCTAssertTrue(library.thread(id: id)?.messages.isEmpty == true, "The saved chat still has a cold tail")
        let oldRevision = try XCTUnwrap(library.thread(id: id)?.revision)
        let changed = NativeChatSyncChat(chatId: id, revision: before.revision, title: "Title from sync",
            createdAt: 1_000, updatedAt: 3_000, pinned: false, archived: false)
        _ = try await files.storage.mergeSyncSnapshot(.init(chat: changed, messages: messages),
            expectedLocalRevision: oldRevision, preferRemoteMetadata: true, refreshPresentation: false)

        let pane = NativeChatPaneStore(paneID: UUID(), runtime: NativeChatRuntimeStub(), provider: .developerDefault,
                                      library: library)
        pane.select(threadID: id)
        await pane.waitForFolderHydration()
        XCTAssertEqual(pane.messages.map(\.content), ["Saved question", "Saved answer"])
        XCTAssertEqual(library.thread(id: id)?.title, "Title from sync")
        XCTAssertNil(pane.errorMessage)
        pane.draft = "A follow-up"
        XCTAssertTrue(pane.canSend)
    }

    private struct M60ProjectChat {
        let root: URL
        let id: UUID
        let library: NativeChatLibraryService
        let storage: NativeChatFolderThreadStorage
        let pane: NativeChatPaneStore
        let runtime: NativeChatRuntimeStub
        let coordinator: NativeChatSyncCoordinator
        let binding: NativeChatSyncCoordinator.Binding
        let client: NativeChatSyncClient
        let cloud: DeleteSyncCloud

        func disk() async throws -> NativeChatSyncSnapshot {
            try await storage.syncSnapshot(threadID: id)
        }

        @MainActor func sync(using worker: NativeChatSyncCoordinator? = nil) async throws -> NativeChatSyncCoordinator.Status {
            let result = try await (worker ?? coordinator).synchronize(binding: binding, client: client)
            try await library.refreshAfterChatSync(excludingUnreadable: Set(result.skipped.keys))
            return result
        }
    }

    private func withM60ProjectChat(_ body: (M60ProjectChat) async throws -> Void) async throws {
        let files = try ChatTransferFolderFixture()
        let library = files.service()
        let runtime = NativeChatRuntimeStub(admitsWorkspaceFixture: true)
        let workspace = WorkspaceStore(makeChatRuntime: { runtime },
            agentApprovalSettings: NativeAgentApprovalSettings(defaults: nil),
            chatApprovalPreferences: NativeChatApprovalPreferences(defaults: nil))
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        do {
            await library.load()
            workspace.bindChatLibrary(library)
            let budget = ProjectResourceBudget()
            let grants = ProjectGrantStorage(rootURL: files.root.appendingPathComponent("project-grants"), budget: budget)
            let access = ProjectAccessService(storage: grants, bookmarks: WriteAccessBookmarks(),
                                              budget: budget, profileID: files.owner)
            let projectWindow = ProjectWindowStore(access: access, reader: LocalDirectoryReader(budget: budget), budget: budget)
            workspace.projects = projectWindow
            let folder = files.root.appendingPathComponent("Sample Project", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let picker = try XCTUnwrap(projectWindow.chooseFolder())
            projectWindow.pickerCompleted(.success([folder]), request: picker)
            projectWindow.rememberAccess = false
            projectWindow.confirmConsent()
            await projectWindow.waitForOpening()
            let project = try XCTUnwrap(workspace.selectedChatProject, projectWindow.errorMessage ?? "Project did not open")
            let thread = try await library.createThread(project: project)
            workspace.selectChat(threadID: thread.id)
            let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
            let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
            await pane.waitForFolderHydration()
            XCTAssertEqual(pane.selectedThreadID, thread.id)
            XCTAssertEqual(pane.threadProject, project)
            workspace.chooseChatApprovalMode(.askForApproval, paneID: paneID, threadID: thread.id,
                                             selectionGeneration: pane.selectionGeneration)
            XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .askForApproval)

            let account = try NativeAccount(ownerId: "sync-fixture", displayName: "Synthetic Account",
                                            email: "sync@example.invalid", organizationId: nil)
            let session = try NativeSession(issuer: NativeIssuer("https://sync.example.invalid"), sessionId: UUID(),
                                            account: account, expiresAt: .now + 600, capabilities: NativeCapability.allCases,
                                            consentScopes: [.chatSync])
            let cloud = DeleteSyncCloud(id: thread.id, seedChat: false)
            let client = NativeChatSyncClient(grant: .init(session: session,
                accessToken: try NativeAccessToken("fna1_" + String(repeating: "q", count: 43))),
                transport: cloud, authorize: {}, now: { .now })
            let binding = NativeChatSyncCoordinator.Binding(key: session.key, profile: files.owner)
            let coordinator = NativeChatSyncCoordinator(storage: files.storage)
            _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
            try await body(.init(root: files.root, id: thread.id, library: library, storage: files.storage, pane: pane,
                                 runtime: runtime, coordinator: coordinator, binding: binding, client: client, cloud: cloud))
        } catch {
            await workspace.finishNativeClose()?.value
            files.remove()
            throw error
        }
        await workspace.finishNativeClose()?.value
        files.remove()
    }

    private func startM60Reply(_ prompt: String, in fixture: M60ProjectChat,
                               after previous: NativeRuntimeGenerateRequest? = nil) async throws -> NativeRuntimeGenerateRequest {
        fixture.pane.draft = prompt
        try await eventually { fixture.pane.canSend }
        XCTAssertTrue(fixture.pane.send(), fixture.pane.errorMessage ?? "Send refused the selected chat")
        do {
            return try await fixture.runtime.nextRequest(after: previous?.requestID)
        } catch {
            XCTFail(fixture.pane.errorMessage ?? "The second Send did not reach the runtime")
            throw error
        }
    }

    private func finishM60Reply(_ prompt: String, with answer: String, in fixture: M60ProjectChat,
                                after previous: NativeRuntimeGenerateRequest? = nil) async throws -> NativeRuntimeGenerateRequest {
        let request = try await startM60Reply(prompt, in: fixture, after: previous)
        await fixture.runtime.emit(.delta(answer), requestID: request.requestID)
        try await eventually { fixture.pane.streamingResponse == answer }
        await fixture.runtime.emit(.completed(text: answer, finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { !fixture.pane.isRunning }
        return request
    }

    private func assertM60Transcript(_ contents: [String], in fixture: M60ProjectChat,
                                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(fixture.pane.selectedThreadID, fixture.id, file: file, line: line)
        XCTAssertEqual(fixture.pane.messages.map(\.content), contents, file: file, line: line)
        XCTAssertFalse(fixture.pane.showsArchiveHistoryPaging, file: file, line: line)
        XCTAssertNil(fixture.pane.errorMessage, file: file, line: line)
    }

    func testLocalTurnReadsUserOpenedLoopbackPageAndStopRemovesBrowserTools() async throws {
        try await exerciseUserOwnedBrowser(usingInlinePage: false)
    }

    func testLocalTurnReadsUserOpenedFixturePageAndStopRemovesBrowserTools() async throws {
        try await exerciseUserOwnedBrowser(usingInlinePage: true)
    }

    private func exerciseUserOwnedBrowser(usingInlinePage: Bool) async throws {
        let server = try await AdmissionLoopbackServer(
            body: "<html><body><main>Distance is 12 km</main></body></html>", contentType: "text/html")
        let url = URL(string: "http://127.0.0.1:\(server.port)/fixture")!
        let runtime = NativeChatRuntimeStub(admitsBrowserFixture: true)
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        workspace.requestPreset(.chatBrowser)
        workspace.selectChat(threadID: thread.id)
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let browserID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .browser })?.id)
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 620, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = session.webView
        window.orderFront(nil)
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        session.navigate(to: url.absoluteString)
        if usingInlinePage {
            try await eventually(timeout: .seconds(4)) {
                session.navigationIssue != nil || session.canAllowBrowserAgent
            }
            session.webView.loadHTMLString("<html><body><main>Distance is 12 km</main></body></html>", baseURL: url)
        }
        do {
            try await eventually(timeout: .seconds(8)) { session.webView.url == url && session.canAllowBrowserAgent }
        } catch {
            XCTFail("Loopback page did not become ready. Requests: \(server.requestCount).")
            return
        }
        workspace.focus(UUID())
        XCTAssertNil(workspace.errorMessage)

        let pane = try XCTUnwrap(workspace.chatStore(for: chatID))
        pane.draft = "Read the shared page"
        do {
            try await eventually { pane.canSend }
        } catch {
            XCTFail("The workspace chat could not send the fixture turn.")
            return
        }
        guard pane.send() else {
            XCTFail("The workspace chat refused Send.")
            return
        }
        let first: NativeRuntimeGenerateRequest
        do {
            first = try await runtime.nextRequest()
        } catch {
            XCTFail("The fake runtime received no request. \(pane.errorMessage ?? "No chat error.")")
            return
        }
        let binding = try XCTUnwrap(first.browserBinding)
        XCTAssertTrue(binding.configuration.tools.contains("browser_snapshot"))
        let result = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_snapshot", arguments: .init()))
        XCTAssertTrue(result.success)
        XCTAssertTrue(result.output.contains("Distance is 12 km"))
        if usingInlinePage {
            let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            let documentID = try XCTUnwrap(snapshot["documentId"] as? String)
            let listed = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId, toolName: "browser_tabs", arguments: .init(documentId: documentID, action: "list")))
            XCTAssertTrue(listed.success, listed.output)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(listed.output.utf8)) as? [String: Any])
            let tabs = try XCTUnwrap(body["tabs"] as? [[String: Any]])
            let selected = try XCTUnwrap(tabs.first { $0["current"] as? Bool == true })
            XCTAssertEqual(selected["tabId"] as? String, browserID.uuidString.lowercased())
            XCTAssertEqual(selected["owner"] as? String, "person")
            let refused = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId, toolName: "browser_tabs",
                arguments: .init(documentId: documentID, action: "close", tabId: browserID.uuidString.lowercased())))
            XCTAssertFalse(refused.success)
            XCTAssertTrue(workspace.browsers.session(for: browserID) === session)
        }
        await runtime.emit(.accepted, requestID: first.requestID)
        await runtime.emit(.completed(text: "Fixture read", finishReason: "stop", usage: nil), requestID: first.requestID)
        try await eventually { !pane.isRunning }
        if !usingInlinePage { XCTAssertGreaterThan(server.requestCount, 0) }

        workspace.browsers.stopAgentAccess()
        pane.draft = "Next turn"
        XCTAssertTrue(pane.send())
        let next = try await runtime.nextRequest(after: first.requestID)
        let opener = try XCTUnwrap(next.browserBinding)
        XCTAssertTrue(opener.configuration.tools.contains("browser_open"))
        let closedPage = try await opener.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: opener.configuration.grantId, toolName: "browser_snapshot", arguments: .init()))
        XCTAssertFalse(closedPage.success, "A stopped page cannot be used without opening a new one")
        XCTAssertNil(pane.providerCapabilityNotice)
        await runtime.emit(.accepted, requestID: next.requestID)
        await runtime.emit(.completed(text: "Fixture text", finishReason: "stop", usage: nil), requestID: next.requestID)
        try await eventually { !pane.isRunning }
    }

    func testExplicitBrowseRequestOpensPrivateLoopbackTabWithoutAnExistingPane() async throws {
        try await exerciseOpeningPrivateBrowser(compact: false)
    }

    func testExplicitBrowseRequestKeepsItsChatWhenCompactLayoutShowsOnlyTheBrowser() async throws {
        try await exerciseOpeningPrivateBrowser(compact: true, readPage: false)
    }

    // Renderer case: run only after the existing macOS system message is gone.
    func testExplicitBrowseRequestReadsLoopbackPageInCompactLayout() async throws {
        try await exerciseOpeningPrivateBrowser(compact: true, readPage: true)
    }

    func testExplicitBrowseRequestOpensWhenNewTabPageCoversChat() async throws {
        try await exerciseOpeningWithConstrainedWorkPanel(coveringNewTabPage: true)
    }

    func testExplicitBrowseRequestOpensWithoutReplacingOccupiedSplit() async throws {
        try await exerciseOpeningWithConstrainedWorkPanel(coveringNewTabPage: false)
    }

    func test531BrowserOpenReusesTheSameChatsPrivateTabOnTheNextTurn() async throws {
        let fixture = try await make531BrowserWorkspace()
        defer { _ = fixture.workspace.finishNativeClose() }
        let server = try await AdmissionLoopbackServer(body: "Nearby fixture", contentType: "text/plain")
        let first = "http://127.0.0.1:\(server.port)/first"
        let firstResult = try await open531Browser(first, in: fixture)
        XCTAssertTrue(firstResult.success)
        let firstTab = try XCTUnwrap(fixture.workspace.layout.panes.first(where: { $0.kind == .browser }))
        let firstSession = try XCTUnwrap(fixture.workspace.browsers.session(for: firstTab.id))
        let second = "http://127.0.0.1:\(server.port)/second"
        let secondResult = try await open531Browser(second, in: fixture)
        XCTAssertTrue(secondResult.success)
        XCTAssertEqual(fixture.workspace.layout.panes.filter { $0.kind == .browser }, [firstTab])
        XCTAssertTrue(fixture.workspace.browsers.session(for: firstTab.id) === firstSession)
        XCTAssertEqual(firstSession.addressInput, second)
    }

    func test531BrowserOpenReusesAnEmptyBrowserPaneBeforeAddingOne() async throws {
        let fixture = try await make531BrowserWorkspace()
        defer { _ = fixture.workspace.finishNativeClose() }
        fixture.workspace.add(.browser)
        let blank = try XCTUnwrap(fixture.workspace.layout.panes.first(where: { $0.kind == .browser }))
        // A reopened layout has pane identities without browser session state or ownership.
        fixture.workspace.browsers.associate(blank.id, with: nil)
        fixture.workspace.focus(fixture.chat.paneID)
        let server = try await AdmissionLoopbackServer(body: "Blank tab fixture", contentType: "text/plain")
        let url = "http://127.0.0.1:\(server.port)/empty"
        let result = try await open531Browser(url, in: fixture)
        XCTAssertTrue(result.success)
        XCTAssertEqual(fixture.workspace.layout.panes.filter { $0.kind == .browser }, [blank])
        let reused = try XCTUnwrap(fixture.workspace.browsers.session(for: blank.id))
        XCTAssertTrue(reused.isAgentOwned)
        XCTAssertFalse(reused.webView.configuration.websiteDataStore.isPersistent)
        XCTAssertEqual(reused.addressInput, url)
    }

    func test531BrowserCanUseThePersonsEmptyPaneButCannotCloseIt() async throws {
        let fixture = try await make531BrowserWorkspace()
        let workspace = fixture.workspace
        defer { _ = workspace.finishNativeClose() }
        let server = try await AdmissionLoopbackServer(body: "Empty pane fixture", contentType: "text/plain")
        workspace.add(.browser)
        let blank = workspace.layout.focusedPaneID
        workspace.focus(fixture.chat.paneID)
        let url = "http://127.0.0.1:\(server.port)/first"
        fixture.chat.draft = "Open \(url) in the browser."
        XCTAssertTrue(fixture.chat.send())
        let request = try await fixture.runtime.nextRequest()
        let binding = try XCTUnwrap(request.browserBinding)
        await fixture.runtime.emit(.accepted, requestID: request.requestID)

        let opened = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_open", arguments: .init(url: url)))
        XCTAssertTrue(opened.success, opened.output)
        XCTAssertEqual(workspace.layout.panes.filter { $0.kind == .browser }.map(\.id), [blank])
        let session = try XCTUnwrap(workspace.browsers.session(for: blank))
        XCTAssertEqual(session.addressInput, url)
        let closed = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_tabs",
            arguments: .init(action: "close", tabId: blank.uuidString.lowercased())))
        XCTAssertFalse(closed.success)
        XCTAssertTrue(workspace.browsers.session(for: blank) === session)

        await fixture.runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil),
                                   requestID: request.requestID)
        try await eventually { !fixture.chat.isRunning }
    }

    func testAgentOpeningAtCapacityReusesItsOwnTabEvenAfterMovingTabs() async throws {
        let fixture = try await make531BrowserWorkspace()
        let workspace = fixture.workspace
        defer { _ = workspace.finishNativeClose() }
        let server = try await AdmissionLoopbackServer(body: "Full workspace fixture", contentType: "text/plain")
        let first = "http://127.0.0.1:\(server.port)/first"
        let firstResult = try await open531Browser(first, in: fixture)
        XCTAssertTrue(firstResult.success)
        let agentTab = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .browser })?.id)
        let agentSession = try XCTUnwrap(workspace.browsers.session(for: agentTab))
        workspace.add(.browser)
        let person = workspace.layout.focusedPaneID
        let retainedSession = try XCTUnwrap(workspace.browsers.session(for: person))
        workspace.add(.code)
        workspace.add(.code)
        workspace.move(person, by: -1)
        XCTAssertEqual(workspace.layout.panes.first(where: { $0.kind == .browser })?.id, person)
        XCTAssertEqual(workspace.layout.panes.count, WorkspaceLayout.maximumPaneCount)
        let panes = workspace.layout.panes
        workspace.focus(fixture.chat.paneID)
        let url = "http://127.0.0.1:\(server.port)/again"
        let result = try await open531Browser(url, in: fixture)
        XCTAssertTrue(result.success)
        XCTAssertEqual(workspace.layout.panes, panes)
        XCTAssertTrue(workspace.browsers.session(for: agentTab) === agentSession)
        XCTAssertEqual(agentSession.addressInput, url)
        XCTAssertTrue(workspace.browsers.session(for: person) === retainedSession)
        XCTAssertNil(workspace.errorMessage)
    }

    func testAgentOpeningLeavesThePersonsTabInTheSameChatAlone() async throws {
        try await checkAgentOpeningPreservesPersonTab(atCapacity: false)
    }

    func testAgentOpeningAtCapacityLeavesThePersonsTabAlone() async throws {
        try await checkAgentOpeningPreservesPersonTab(atCapacity: true)
    }

    private func checkAgentOpeningPreservesPersonTab(atCapacity: Bool) async throws {
        let fixture = try await make531BrowserWorkspace()
        let workspace = fixture.workspace
        defer { _ = workspace.finishNativeClose() }
        let server = try await AdmissionLoopbackServer(body: "A page", contentType: "text/plain")
        let personalURL = "http://127.0.0.1:\(server.port)/personal"
        let requestedURL = "http://127.0.0.1:\(server.port)/requested"
        workspace.add(.browser)
        let personTab = workspace.layout.focusedPaneID
        let person = try XCTUnwrap(workspace.browsers.session(for: personTab))
        workspace.focus(fixture.chat.paneID)
        person.navigate(to: personalURL)
        let originalOwner = try XCTUnwrap(workspace.browsers.owner(of: personTab))
        XCTAssertEqual(originalOwner.threadID, fixture.chat.selectedThreadID)
        if atCapacity {
            while workspace.layout.panes.count < WorkspaceLayout.maximumPaneCount { workspace.add(.code) }
            // The person moved to a different chat before asking the agent to open a page.
            let library = try XCTUnwrap(workspace.chatLibrary)
            let otherChat = try await library.createThread()
            workspace.selectChat(threadID: otherChat.id)
        }
        workspace.focus(fixture.chat.paneID)

        fixture.chat.draft = "Open \(requestedURL) in the browser."
        XCTAssertTrue(fixture.chat.send())
        let request = try await fixture.runtime.nextRequest()
        let binding = try XCTUnwrap(request.browserBinding)
        await fixture.runtime.emit(.accepted, requestID: request.requestID)
        let result = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_open", arguments: .init(url: requestedURL)))

        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(workspace.layout.panes.filter { $0.kind == .browser }.count, 2)
        let listed = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_tabs", arguments: .init(action: "list")))
        XCTAssertTrue(listed.success, listed.output)
        XCTAssertFalse(listed.output.contains(personTab.uuidString.lowercased()))
        let close = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_tabs",
            arguments: .init(action: "close", tabId: personTab.uuidString.lowercased())))
        XCTAssertFalse(close.success)
        XCTAssertTrue(workspace.browsers.session(for: personTab) === person)
        XCTAssertFalse(person.isTornDown)
        XCTAssertEqual(person.addressInput, personalURL)
        XCTAssertEqual(workspace.browsers.owner(of: personTab), originalOwner)

        await fixture.runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil),
                                   requestID: request.requestID)
        try await eventually { !fixture.chat.isRunning }
    }

    func testM64FullPersonalLayoutStillOpensAnAgentBrowser() async throws {
        let fixture = try await make531BrowserWorkspace()
        let workspace = fixture.workspace
        defer { _ = workspace.finishNativeClose() }
        for _ in 1..<WorkspaceLayout.maximumPaneCount { workspace.add(.code) }
        workspace.focus(fixture.chat.paneID)
        let originalLayout = workspace.layout
        let server = try await AdmissionLoopbackServer(body: "Agent browser fixture", contentType: "text/plain")
        let result = try await open531Browser("http://127.0.0.1:\(server.port)/extra", in: fixture)
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(Array(workspace.layout.panes.prefix(originalLayout.panes.count)), originalLayout.panes)
        XCTAssertEqual(workspace.layout.panes.count, originalLayout.panes.count + 1)
        XCTAssertFalse(workspace.canAddPane)
        XCTAssertNil(workspace.errorMessage)
        XCTAssertNil(fixture.chat.errorMessage)
        XCTAssertTrue(fixture.chat.messages.contains { $0.content == "The chat can continue." })
    }

    func test531BrowserGrantFromAReopenedCompactWorkspaceWithAnEmptyTab() async throws {
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let chatPane = PaneInstance(kind: .chat)
        let oldBrowser = PaneInstance(kind: .browser)
        let scene = try WorkspaceScenePresentation(sceneID: UUID(), revision: 1,
            layout: WorkspaceLayout(panes: [chatPane, oldBrowser], focusedPaneID: chatPane.id),
            chatSelections: [.init(paneID: chatPane.id, threadID: thread.id)])
        let saved = try WorkspacePresentationDocument(profileID: owner, revision: 1,
            preferredSceneID: scene.sceneID, scenes: [scene])
        let restored = try WorkspacePresentationDocument.decode(saved.encoded())
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner,
            storage: WorkspacePresentationMemoryStorage(restored))
        await coordinator.load()
        let runtime = NativeChatRuntimeStub(admitsBrowserFixture: true)
        let workspace = WorkspaceStore(makeChatRuntime: { runtime },
            presentationSession: coordinator.claim(sceneID: scene.sceneID))
        defer { _ = workspace.finishNativeClose() }
        workspace.bindChatLibrary(library)
        workspace.setWorkPanelCompactMode(true)
        let chat = try XCTUnwrap(workspace.chatStore(for: chatPane.id))
        let browser = try XCTUnwrap(workspace.browsers.session(for: oldBrowser.id))
        XCTAssertEqual(chat.selectedThreadID, thread.id)
        XCTAssertTrue(browser.addressInput.isEmpty)
        XCTAssertTrue(workspace.isPaneVisible(chatPane.id))
        XCTAssertFalse(workspace.isPaneVisible(oldBrowser.id))
        try await check531OpeningGrantFromComposer(in: (workspace, chat, runtime))
    }

    func test531BrowserGrantWithAnotherChatsTabInFront() async throws {
        let fixture = try await make531BrowserWorkspace()
        let workspace = fixture.workspace
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let otherBrowser = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .browser }))
        workspace.browsers.associate(otherBrowser.id, with: .init(paneID: UUID(), threadID: UUID(), selection: 0))
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, otherBrowser.id)
        XCTAssertTrue(workspace.isPaneVisible(otherBrowser.id))
        XCTAssertTrue(workspace.isPaneVisible(fixture.chat.paneID))
        try await check531OpeningGrantFromComposer(in: fixture)
    }

    func test531HostedBrowserReadsTheHeadingTwiceAtFivePanesAndInCompactMode() async throws {
        _ = NSApplication.shared
        let fixture = try await make531BrowserWorkspace()
        let workspace = fixture.workspace
        let chat = fixture.chat
        let heading = "Registry Services Fixture"
        let server = try await AdmissionLoopbackServer(
            body: "<html><head><title>Registry fixture</title></head><body><h1>\(heading)</h1></body></html>",
            contentType: "text/html")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        let fixtureClient = URLSession(configuration: configuration)
        defer { fixtureClient.invalidateAndCancel() }
        workspace.add(.browser)
        for _ in workspace.layout.panes.count..<WorkspaceLayout.maximumPaneCount { workspace.add(.code) }
        workspace.focus(chat.paneID)
        XCTAssertEqual(workspace.layout.panes.count, WorkspaceLayout.maximumPaneCount)
        let browserPane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .browser })

        let library = try XCTUnwrap(workspace.chatLibrary)
        let suite = "Fusion531BrowserWindow-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let models = NativeModelConnectionStore(preferences: AdmissionPreferences(), vault: AdmissionVault(), catalog: AdmissionCatalog())
        await models.load()
        let choice = NativeChatModelSelectionStore(defaults: defaults)
        choice.load(local: models)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let host = NSHostingView(rootView: WorkspaceCanvasView(workspace: workspace)
            .environment(library).environment(models).environment(choice).environment(codex).environment(claude)
            .defaultAppStorage(defaults).environment(\.fusionMotionDisabled, true))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1180, height: 520),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close(); _ = workspace.finishNativeClose() }
        func workspaceContainer(in view: NSView) -> NativePaneScrollView.PaneScrollContainer? {
            if let container = view as? NativePaneScrollView.PaneScrollContainer { return container }
            return view.subviews.lazy.compactMap { workspaceContainer(in: $0) }.first
        }
        try await eventually {
            host.layoutSubtreeIfNeeded()
            return workspaceContainer(in: host)?.visiblePaneIDs.contains(chat.paneID) == true
        }
        let container = try XCTUnwrap(workspaceContainer(in: host))
        XCTAssertFalse(workspace.workPanelCompactMode)

        let prompt = "Open [https://www.iana.org](https://www.iana.org) in the browser and tell me the heading."
        var firstBrowser: LocalPreviewSession?
        var priorRequestID: String?
        for turn in 1...2 {
            if turn == 2 {
                window.setContentSize(NSSize(width: 550, height: 520))
                try await eventually {
                    host.layoutSubtreeIfNeeded()
                    return workspace.workPanelCompactMode && container.visiblePaneIDs.contains(chat.paneID)
                }
            }
            chat.draft = prompt
            try await eventually { workspace.canActivateChatSend(from: chat.paneID) }
            workspace.activateChatSend(from: chat.paneID, expectedChat: chat)
            let request = try await fixture.runtime.nextRequest(after: priorRequestID)
            priorRequestID = request.requestID
            XCTAssertEqual(request.prompt, prompt)
            let binding = try XCTUnwrap(request.browserBinding)
            XCTAssertTrue(binding.configuration.tools.contains("browser_open"))
            await fixture.runtime.emit(.accepted, requestID: request.requestID)
            chat.draft = "Keep this draft"
            // The synthetic model maps the public destination to an isolated test page.
            let url = "http://127.0.0.1:\(server.port)/registry-\(turn)"
            let opening = Task {
                try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
                    grantID: binding.configuration.grantId, toolName: "browser_open", arguments: .init(url: url)))
            }
            defer { opening.cancel() }
            try await eventually { chat.browserNavigationReview.pending != nil }
            let localReview = try XCTUnwrap(chat.browserNavigationReview.pending)
            XCTAssertEqual(localReview.text, "Open 127.0.0.1 on your local network?")
            chat.browserNavigationReview.resolve(localReview.id, allow: true)
            let opened = try await opening.value
            XCTAssertTrue(opened.success, opened.output)
            let tabs = workspace.layout.panes.filter { $0.kind == .browser }
            XCTAssertEqual(tabs, [browserPane])
            let tab = try XCTUnwrap(tabs.first)
            let session = try XCTUnwrap(workspace.browsers.session(for: tab.id))
            if let firstBrowser {
                XCTAssertTrue(session === firstBrowser)
            } else {
                firstBrowser = session
            }
            try await eventually {
                host.layoutSubtreeIfNeeded()
                return container.visiblePaneIDs.contains(tab.id) && session.webView.window === window
            }
            try await eventually(timeout: .seconds(4)) {
                session.navigationIssue != nil || session.canAllowBrowserAgent
            }
            if session.webView.url?.absoluteString != url || !session.canAllowBrowserAgent {
                // The sandbox can block WebKit's network process. Fetch the same
                // bytes through the test process, then exercise the real DOM and snapshot.
                let fixtureURL = try XCTUnwrap(URL(string: url))
                let (bytes, response) = try await fixtureClient.data(from: fixtureURL)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
                print("Turn \(turn) loaded the loopback fixture into the mounted renderer.")
                session.webView.loadHTMLString(String(decoding: bytes, as: UTF8.self), baseURL: fixtureURL)
            }
            do {
                try await eventually(timeout: .seconds(12)) {
                    host.layoutSubtreeIfNeeded()
                    return container.visiblePaneIDs.contains(tab.id) && session.webView.window === window
                        && session.webView.url?.absoluteString == url && session.canAllowBrowserAgent
                }
            } catch {
                let mounted = session.webView.window === window
                let visible = container.visiblePaneIDs.contains(tab.id)
                XCTFail("Turn \(turn): Browser ready timeout. Pane visible: \(visible), renderer mounted: \(mounted), " +
                    "HTTP requests: \(server.requestCount), URL: \(session.webView.url?.absoluteString ?? "none"), " +
                    "navigation issue: \(session.navigationIssue ?? "none").")
                return
            }
            XCTAssertEqual(session.addressInput, url)
            XCTAssertEqual(container.visiblePaneIDs.contains(chat.paneID), turn == 1)
            let snapshot = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId, toolName: "browser_snapshot", arguments: .init()))
            XCTAssertTrue(snapshot.success, snapshot.output)
            XCTAssertTrue(snapshot.output.contains(heading))
            let page = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(snapshot.output.utf8)) as? [String: Any])
            XCTAssertEqual(page["url"] as? String, url)
            await fixture.runtime.emit(.completed(text: heading, finishReason: "stop", usage: nil),
                                       requestID: request.requestID)
            try await eventually { !chat.isRunning }
            XCTAssertEqual(chat.draft, "Keep this draft")
            if turn == 2 {
                XCTAssertTrue(workspace.canReturnToChat(fromAgentBrowser: tab.id))
                workspace.returnToChat(fromAgentBrowser: tab.id)
                try await eventually {
                    host.layoutSubtreeIfNeeded()
                    return container.visiblePaneIDs.contains(chat.paneID)
                }
                XCTAssertTrue(workspace.canActivateChatSend(from: chat.paneID))
            }
        }
        XCTAssertGreaterThanOrEqual(server.requestCount, 2)
        XCTAssertEqual(chat.messages.filter { $0.content == heading }.count, 2)
    }

    private func check531OpeningGrantFromComposer(in fixture: Browser531Fixture) async throws {
        let prompt = "Open [https://www.iana.org](https://www.iana.org) in the browser and tell me the heading."
        fixture.chat.draft = prompt
        try await eventually { fixture.workspace.canActivateChatSend(from: fixture.chat.paneID) }
        fixture.workspace.activateChatSend(from: fixture.chat.paneID, expectedChat: fixture.chat)
        let request = try await fixture.runtime.nextRequest()
        XCTAssertEqual(request.prompt, prompt)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(request)) as? [String: Any])
        let grant = try XCTUnwrap(envelope["browser"] as? [String: Any])
        let tools = try XCTUnwrap(grant["tools"] as? [String])
        XCTAssertTrue(tools.contains("browser_open"))
        let binding = try XCTUnwrap(request.browserBinding)
        await fixture.runtime.emit(.accepted, requestID: request.requestID)
        let snapshot = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_snapshot", arguments: .init()))
        XCTAssertFalse(snapshot.success, "The grant must not expose a tab that belongs to another chat")
        XCTAssertEqual(snapshot.output, "Call browser_open first.")
        await fixture.runtime.emit(.completed(text: "Fixture reply", finishReason: "stop", usage: nil),
                                   requestID: request.requestID)
        try await eventually { !fixture.chat.isRunning }
    }

    private typealias Browser531Fixture = (workspace: WorkspaceStore, chat: NativeChatPaneStore,
                                           runtime: NativeChatRuntimeStub)

    private func make531BrowserWorkspace() async throws -> Browser531Fixture {
        let runtime = NativeChatRuntimeStub(admitsBrowserFixture: true)
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        return (workspace, try XCTUnwrap(workspace.chatStore(for: workspace.layout.focusedPaneID)), runtime)
    }

    private func open531Browser(_ url: String, in fixture: Browser531Fixture) async throws -> NativeBrowserToolResult {
        let prior = (await fixture.runtime.receivedRequests()).last?.requestID
        fixture.chat.draft = "Open \(url) in the browser."
        XCTAssertTrue(fixture.chat.send())
        let request = try await fixture.runtime.nextRequest(after: prior)
        let binding = try XCTUnwrap(request.browserBinding)
        await fixture.runtime.emit(.accepted, requestID: request.requestID)
        let result = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_open", arguments: .init(url: url)))
        await fixture.runtime.emit(.completed(text: "The chat can continue.", finishReason: "stop", usage: nil),
                                   requestID: request.requestID)
        try await eventually { !fixture.chat.isRunning }
        return result
    }

    private func exerciseOpeningWithConstrainedWorkPanel(coveringNewTabPage: Bool) async throws {
        let server = try await AdmissionLoopbackServer(
            body: "<html><body><main>Cedar Cafe</main></body></html>", contentType: "text/html")
        let runtime = NativeChatRuntimeStub(admitsBrowserFixture: true)
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        defer { _ = workspace.finishNativeClose() }
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: chatID))
        var oldSplitID: UUID?

        if !coveringNewTabPage {
            workspace.add(.code)
            let codeID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
            workspace.usePaneAsPrimary(codeID)
            workspace.add(.terminal)
            let terminalID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .terminal })?.id)
            workspace.toggleWorkbenchSplit(terminalID)
            workspace.focus(chatID)
            XCTAssertEqual(workspace.layout.workPanel.primaryPaneID, codeID)
            XCTAssertEqual(workspace.layout.splitPaneID, terminalID)
            XCTAssertEqual(workspace.layout.focusedPaneID, chatID)
            oldSplitID = terminalID
        }

        let url = "http://127.0.0.1:\(server.port)/fixture"
        pane.draft = "Use the browser to read \(url)"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let binding = try XCTUnwrap(request.browserBinding)
        await runtime.emit(.accepted, requestID: request.requestID)
        pane.draft = "Keep this draft"
        if coveringNewTabPage {
            workspace.setNewTabPagePresented(true)
            XCTAssertTrue(workspace.isNewTabPagePresented)
            XCTAssertEqual(workspace.layout.focusedPaneID, chatID)
        }

        let open = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_open", arguments: .init(url: url)))
        XCTAssertTrue(open.success, open.output)
        let browserID = try XCTUnwrap(workspace.layout.panes.last(where: { $0.kind == .browser })?.id)
        XCTAssertEqual(open.output, #"{"status":"opened","tabId":"\#(browserID.uuidString.lowercased())"}"#)
        XCTAssertTrue(workspace.isPaneVisible(browserID), "The agent-opened page must be shown")
        XCTAssertEqual(workspace.layout.splitPaneID, oldSplitID, "Opening must keep the person's split pane")
        if coveringNewTabPage {
            XCTAssertFalse(workspace.isNewTabPagePresented, "Opening must remove the covering page")
        }
        XCTAssertEqual(pane.draft, "Keep this draft")
        await runtime.emit(.completed(text: "Fixture read", finishReason: "stop", usage: nil),
                           requestID: request.requestID)
        try await eventually { !pane.isRunning }

        XCTAssertTrue(workspace.canReturnToChat(fromAgentBrowser: browserID))
        workspace.returnToChat(fromAgentBrowser: browserID)
        XCTAssertTrue(workspace.isPaneVisible(chatID))
        XCTAssertEqual(workspace.layout.focusedPaneID, chatID)
        XCTAssertEqual(pane.draft, "Keep this draft")
        XCTAssertTrue(workspace.canActivateChatSend(from: chatID))
    }

    private func exerciseOpeningPrivateBrowser(compact: Bool, readPage: Bool = true) async throws {
        let server = try await AdmissionLoopbackServer(
            body: "<html><body><main>Cedar Cafe</main></body></html>", contentType: "text/html")
        let runtime = NativeChatRuntimeStub(admitsBrowserFixture: true)
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        workspace.setWorkPanelCompactMode(compact)
        defer { _ = workspace.finishNativeClose() }
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: chatID))
        XCTAssertFalse(workspace.layout.panes.contains { $0.kind == .browser })

        let url = "http://127.0.0.1:\(server.port)/fixture"
        pane.draft = "Find good coffee shops using the browser at \(url)"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let binding = try XCTUnwrap(request.browserBinding)
        XCTAssertEqual(binding.configuration.tabScoped, true)
        await runtime.emit(.accepted, requestID: request.requestID)
        pane.draft = "Keep this draft"
        let open = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_open", arguments: .init(url: url)))
        XCTAssertTrue(open.success, open.output)
        let browserID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .browser })?.id)
        XCTAssertEqual(open.output, #"{"status":"opened","tabId":"\#(browserID.uuidString.lowercased())"}"#)
        XCTAssertTrue(workspace.isPaneVisible(browserID))
        XCTAssertEqual(pane.draft, "Keep this draft")
        if compact {
            XCTAssertFalse(workspace.isPaneVisible(chatID))
            XCTAssertEqual(workspace.layout.focusedPaneID, browserID)
            if !readPage {
                await runtime.emit(.completed(text: "Browser opened", finishReason: "stop", usage: nil),
                                   requestID: request.requestID)
                try await eventually { !pane.isRunning }
                XCTAssertTrue(workspace.canReturnToChat(fromAgentBrowser: browserID))
                workspace.returnToChat(fromAgentBrowser: browserID)
                XCTAssertTrue(workspace.isPaneVisible(chatID))
                XCTAssertEqual(pane.draft, "Keep this draft")
                XCTAssertTrue(workspace.canActivateChatSend(from: chatID))
                return
            }
        } else {
            XCTAssertEqual(workspace.layout.focusedPaneID, chatID,
                "An agent-opened browser must leave the chat selected")
            XCTAssertTrue(workspace.isPaneVisible(chatID))
        }
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))
        XCTAssertTrue(session.isAgentOwned)
        XCTAssertFalse(session.webView.configuration.websiteDataStore.isPersistent)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 620, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = session.webView
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        XCTAssertEqual(session.addressInput, url)
        if compact {
            try await eventually(timeout: .seconds(12)) {
                server.requestCount > 0 && session.webView.url?.absoluteString == url && session.canAllowBrowserAgent
            }
        } else {
            try await eventually(timeout: .seconds(4)) {
                session.navigationIssue != nil || session.canAllowBrowserAgent
            }
            session.webView.loadHTMLString("<html><body><main>Cedar Cafe</main></body></html>",
                                           baseURL: try XCTUnwrap(URL(string: url)))
            try await eventually { session.canAllowBrowserAgent }
        }
        let read = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_snapshot", arguments: .init()))
        XCTAssertTrue(read.success)
        XCTAssertTrue(read.output.contains("Cedar Cafe"))
        XCTAssertTrue(binding.configuration.tools.contains("browser_tabs"),
            "An agent-opened browser grants own-tab management scoped to this chat")
        await runtime.emit(.completed(text: "Fixture read", finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { !pane.isRunning }
        if compact {
            XCTAssertTrue(workspace.canReturnToChat(fromAgentBrowser: browserID))
            workspace.returnToChat(fromAgentBrowser: browserID)
            XCTAssertTrue(workspace.isPaneVisible(chatID))
            XCTAssertEqual(pane.draft, "Keep this draft")
        }
        pane.draft = "Follow up after browser open"
        XCTAssertTrue(workspace.canActivateChatSend(from: chatID))
        let send = ChatComposerPrimaryAction(isRunning: false, canContinue: false,
            draftIsEmpty: false, canSend: workspace.canActivateChatSend(from: chatID),
            stop: { XCTFail("Expected Send") }, continueResponse: { XCTFail("Expected Send") },
            send: { workspace.activateChatSend(from: chatID, expectedChat: pane) })
        XCTAssertTrue(send.isEnabled)
        send.activate()
        let followUp = try await runtime.nextRequest(after: request.requestID)
        XCTAssertEqual(followUp.prompt, "Follow up after browser open")
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 2)
        await runtime.emit(.accepted, requestID: followUp.requestID)
        await runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil), requestID: followUp.requestID)
        try await eventually { !pane.isRunning }
    }

    func testVisibleUnfocusedComposerSendActionSelectsChatAndStartsOneTurn() async throws {
        let runtime = NativeChatRuntimeStub()
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        defer { _ = workspace.finishNativeClose() }
        let chatID = workspace.layout.focusedPaneID
        let chat = try XCTUnwrap(workspace.chatStore(for: chatID))
        workspace.add(.code)
        XCTAssertTrue(workspace.isPaneVisible(chatID))
        XCTAssertNotEqual(workspace.layout.focusedPaneID, chatID)
        chat.draft = "One follow-up"
        XCTAssertFalse(workspace.canSubmitChat(from: chatID))

        // Exercise the composer's button gate and its Send callback as one activation.
        let action = ChatComposerPrimaryAction(isRunning: false, canContinue: false,
            draftIsEmpty: false, canSend: workspace.canActivateChatSend(from: chatID),
            stop: { XCTFail("Stop is not the primary action") },
            continueResponse: { XCTFail("Continue is not the primary action") },
            send: { workspace.activateChatSend(from: chatID, expectedChat: chat) })
        XCTAssertEqual(action.mode, .send)
        XCTAssertTrue(action.isEnabled)
        XCTAssertNil(workspace.chatSendUnavailableReason(from: chatID))
        guard action.isEnabled else { return }
        action.activate()
        XCTAssertEqual(workspace.layout.focusedPaneID, chatID)
        let request = try await runtime.nextRequest()
        XCTAssertEqual(request.prompt, "One follow-up")
        let requestsAfterClick = await runtime.requestCount()
        XCTAssertEqual(requestsAfterClick, 1)
        await runtime.emit(.accepted, requestID: request.requestID)
        await runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { !chat.isRunning }
        let finalRequests = await runtime.requestCount()
        XCTAssertEqual(finalRequests, 1)
    }

    func testBrowserOpeningRequiresAnExplicitCurrentRequest() {
        XCTAssertTrue(NativeBrowserIntent.isExplicit("Use a browser to find coffee shops"))
        XCTAssertTrue(NativeBrowserIntent.isExplicit("Please search the web for coffee shops"))
        XCTAssertFalse(NativeBrowserIntent.isExplicit("Write a script without opening a browser"))
        XCTAssertFalse(NativeBrowserIntent.isExplicit("Use a browser only if I ask later. Do not browse now."))
        XCTAssertFalse(NativeBrowserIntent.isExplicit("Open a file named browser.swift"))
    }

    func testBrowsingCanBeMentionedAnywhereInTheUsersMessage() {
        let prompts = [
            "Can you please use a browser and find coffee shops",
            "Find good coffee shops in Washington using a browser",
            "Find good coffee shops online",
            "Go to python.org and tell me the latest version",
            "Open github.com",
            "Use your browser to find the opening hours",
            "I need you to use a browser for this",
            "Use a browser to find a cafe, but do not book anything",
            "Por favor, busca en internet cafeterías abiertas",
            "近くのカフェをウェブで探して",
        ]
        for prompt in prompts {
            XCTAssertTrue(NativeBrowserIntent.isExplicit(prompt), prompt)
        }
    }

    func testOrdinaryChatOffersBrowserOpenBeforeItNeedsApproval() async throws {
        let runtime = NativeChatRuntimeStub(admitsBrowserFixture: true)
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        defer { _ = workspace.finishNativeClose() }
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: chatID))
        pane.draft = "Find a cafe with outdoor seating"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        XCTAssertTrue(request.browserBinding?.configuration.tools.contains("browser_open") == true)
        XCTAssertFalse(workspace.layout.panes.contains { $0.kind == .browser })
        await runtime.emit(.accepted, requestID: request.requestID)
        let binding = try XCTUnwrap(request.browserBinding)
        let opening = NativeBrowserToolCall(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_open", arguments: .init(text: "outdoor cafes"))
        let openingTask = Task { try await binding.execute(opening) }
        try await eventually { pane.browserNavigationReview.pending != nil }
        let question = try XCTUnwrap(pane.browserNavigationReview.pending)
        XCTAssertEqual(question.text, "Open a browser to search for outdoor cafes?")
        XCTAssertFalse(workspace.layout.panes.contains { $0.kind == .browser })
        pane.browserNavigationReview.resolve(question.id, allow: false)
        let declined = try await openingTask.value
        XCTAssertFalse(declined.success)
        let repeated = try await binding.execute(opening)
        XCTAssertFalse(repeated.success)
        XCTAssertNil(pane.browserNavigationReview.pending)
        XCTAssertFalse(workspace.layout.panes.contains { $0.kind == .browser })
        await runtime.emit(.completed(text: "Fixture text", finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { !pane.isRunning }
    }

    func test74XPrivatePreRequestFailurePersistsSettingsProofAndRetryAcrossReload() async throws {
        let fixture = try ChatTransferFolderFixture()
        defer { fixture.remove() }
        let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: fixture.owner)
        let profile = ChatCleanupTestProfile(fixture.owner)
        let library = NativeChatLibraryService(ownerID: fixture.owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library)
        pane.select(threadID: thread.id)
        pane.draft = "Synthetic LAN retry prompt"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let details = try NativeProviderFailureDetails(httpStatus: nil, providerCode: nil,
            providerOutputObserved: false, transportCode: "EHOSTUNREACH", localNetworkEndpoint: true)
        await runtime.fail(.runtimeFailure(code: "provider-connection-failed-before-request",
            message: "PRIVATE_BODY_TOKEN", provider: details), requestID: request.requestID)
        try await eventually { pane.state == .failed }
        await pane.drain().value
        let drained = await library.drain(threadID: thread.id)
        XCTAssertTrue(drained)
        let saved = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(saved.executions.last?.failureCode, .providerConnectionFailedBeforeRequest)
        XCTAssertEqual(saved.executions.last?.failureDiagnostic?.localNetworkEndpoint, true)
        XCTAssertTrue(pane.canRetryLastResponse)
        XCTAssertTrue(pane.transcriptItems.contains {
            if case .terminal(_, let presentation) = $0 {
                return presentation.localNetworkSettingsAvailable && presentation.isRetryEligible
            }
            return false
        })
        let bytes = try fixture.rootBytes()
        XCTAssertFalse(bytes.values.contains { String(decoding: $0, as: UTF8.self).contains("PRIVATE_BODY_TOKEN") })
        let reloaded = NativeChatLibraryService(ownerID: fixture.owner, profile: profile, storage: storage)
        await reloaded.load()
        try await reloaded.hydrateFolderThread(thread.id)
        let restored = NativeChatPaneStore(paneID: UUID(), runtime: NativeChatRuntimeStub(),
            provider: .developerDefault, library: reloaded)
        restored.select(threadID: thread.id)
        XCTAssertEqual(reloaded.thread(id: thread.id), saved)
        try await eventually { restored.canRetryLastResponse }
        XCTAssertTrue(restored.transcriptItems.contains {
            if case .terminal(_, let presentation) = $0 {
                return presentation.localNetworkSettingsAvailable && presentation.isRetryEligible
            }
            return false
        })
        await restored.retire().value
        await pane.retire().value
    }

    func testComposerAttachmentOnlyRequestAndImageCapabilityRefusal() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("ComposerSend-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("fixture.png")
        let bytes = Data([137, 80, 78, 71, 13, 10, 26, 10])
        try bytes.write(to: image)
        let attachments = try NativeComposerAttachment.admittingPickerSelection([image])
        let provider = NativeLocalModelProvider.developerDefault
        for vision in [false, true] {
            let runtime = NativeChatRuntimeStub()
            let store = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
                configuration: { .init(provider: provider, supportsVision: vision) })
            store.replaceComposerAttachments(attachments, generation: store.selectionGeneration)
            if !vision { store.draft = "What is this image of?" }
            XCTAssertEqual(store.canSend, vision)
            XCTAssertEqual(store.send(), vision)
            if !vision {
                XCTAssertEqual(store.localImageAttachmentNotice,
                    "\(provider.modelId) can't read images. Pick a model that can, or remove the image.")
                XCTAssertEqual(store.draft, "What is this image of?")
                XCTAssertEqual(store.composerAttachments, attachments)
                let count = await runtime.requestCount()
                XCTAssertEqual(count, 0)
                continue
            }
            let request = try await runtime.nextRequest()
            XCTAssertEqual(request.prompt, "Review the attached context.")
            XCTAssertEqual(request.attachments, [.init(name: "fixture.png", mediaType: "image/png", bytes: bytes)])
            XCTAssertNil(request.workspace)
            await runtime.emit(.completed(text: "Fixture response", finishReason: "stop", usage: nil),
                requestID: request.requestID)
            try await eventually { store.state == .idle }
            XCTAssertTrue(store.composerAttachments.isEmpty)
        }
    }

    func testDurableAttachmentTurnRetainsOnlyReplayRefusalAfterReload() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("ComposerReplay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("fixture.txt")
        let fixture = "Synthetic attachment bytes must never be persisted."
        try Data(fixture.utf8).write(to: source)

        let owner = LocalProfileID()
        let chatFiles = try ProjectDirectoryFixture()
        defer { try? chatFiles.remove() }
        let storage = NativeChatFolderThreadStorage(rootURL: chatFiles.root, owner: owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner), storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let runtime = NativeChatRuntimeStub()
        let store = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library)
        store.select(threadID: thread.id)
        store.draft = "Read attached fixture"
        try await eventually { store.canSend }
        store.replaceComposerAttachments(try NativeComposerAttachment.admittingPickerSelection([source]),
                                         generation: store.selectionGeneration)
        XCTAssertTrue(store.send())
        let request = try await runtime.nextRequest()
        XCTAssertEqual(request.attachments.first?.bytes, Data(fixture.utf8))
        await runtime.emit(.completed(text: "Fixture reviewed", finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { store.state == .idle }
        try await eventually { await library.drain(threadID: thread.id) }

        let stored = try XCTUnwrap(library.thread(id: thread.id))
        let bytes = try JSONEncoder().encode(stored)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(fixture))
        let decoded = try JSONDecoder().decode(NativeChatThreadRecord.self, from: bytes)
        let sent = try XCTUnwrap(decoded.messages.first)
        XCTAssertEqual(sent.content, "Read attached fixture")
        XCTAssertTrue(sent.composerAttachmentsIncluded)
        XCTAssertFalse(library.canRetry(threadID: thread.id))
        XCTAssertFalse(library.canEdit(threadID: thread.id, messageID: sent.id))
        await store.retire().value
    }

    func testTextOnlyModelSendsWithoutAcquiringToolsAndExplainsWhy() async throws {
        let runtime = NativeChatRuntimeStub()
        var toolBindingAttempts = 0
        let provider = NativeLocalModelProvider.developerDefault
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
            configuration: { .init(provider: provider, supportsFunctionCalling: false) },
            workspaceBinding: { toolBindingAttempts += 1; return nil },
            browserBinding: { toolBindingAttempts += 1; return nil })
        pane.draft = "Reply with plain text"
        XCTAssertTrue(pane.send())
        XCTAssertEqual(pane.providerCapabilityNotice, "This model does not support tools. Fusion is sending text only.")
        let request = try await runtime.nextRequest()
        XCTAssertNil(request.workspace)
        XCTAssertNil(request.browser)
        XCTAssertNil(request.memory)
        XCTAssertEqual(toolBindingAttempts, 0)
        pane.cancel()
        await pane.drain().value
    }

    func testAllNonSubscriptionFailureNoticesKeepTheConversationAndOmitCredential() async throws {
        let credential = "synthetic-six-route-pane-key"
        let cases: [(String, Int?, String)] = [
            ("provider-authentication", 401, "refused authentication"),
            ("provider-authentication", 403, "refused authentication"),
            ("provider-rate-limited", 429, "retry after 120 seconds"),
            ("provider-model-unavailable", 404, "model ID"),
            ("provider-context-exceeded", 413, "The model server rejected the context for fixture-model. Fusion estimated 16 input tokens and used a limit of 16,384 tokens (automatic default). Check the model’s context limit on the server."),
            ("provider-tool-schema-rejected", 400, "tool schemas"),
            ("provider-request-rejected", 400, "tools or images"),
            ("provider-unreachable", nil, "could not connect"),
            ("provider-response-invalid", nil, "invalid response"),
        ]
        let owner = LocalProfileID()
        let chatFiles = try ProjectDirectoryFixture()
        defer { try? chatFiles.remove() }
        let storage = NativeChatFolderThreadStorage(rootURL: chatFiles.root, owner: owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner), storage: storage)
        await library.load()
        for kind in NativeLocalProviderKind.localCases {
            for (code, status, expected) in cases {
                let provider = NativeLocalModelProvider(kind: kind, providerId: kind.rawValue, modelId: "fixture-model",
                    baseUrl: kind.publicAPIEndpoint ?? "http://127.0.0.1:19999/v1")
                let thread = try await library.createThread()
                let runtime = NativeChatRuntimeStub()
                let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
                    configuration: { .init(provider: provider, apiKey: credential) }, library: library)
                pane.select(threadID: thread.id)
                pane.draft = "Prior fixture message"
                try await eventually { pane.canSend }
                XCTAssertTrue(pane.send())
                let prior = try await runtime.nextRequest()
                await runtime.emit(.accepted, requestID: prior.requestID)
                await runtime.emit(.delta("Prior fixture reply"), requestID: prior.requestID)
                await runtime.emit(.completed(text: "Prior fixture reply", finishReason: "stop", usage: nil), requestID: prior.requestID)
                try await eventually { pane.state == .idle }
                try await eventually { await library.drain(threadID: thread.id) }
                let before = try XCTUnwrap(library.thread(id: thread.id))
                pane.draft = "Fixture failure prompt"
                try await eventually { pane.canSend }
                XCTAssertTrue(pane.send())
                let request = try await runtime.nextRequest(after: prior.requestID)
                let details = try status.map { try NativeProviderFailureDetails(httpStatus: $0, providerCode: nil,
                    retryAfterSeconds: $0 == 429 ? 120 : nil) }
                await runtime.emit(.accepted, requestID: request.requestID)
                if code == "provider-unreachable" {
                    await runtime.emit(.delta("Partial before failure"), requestID: request.requestID)
                    try await eventually { pane.streamingResponse == "Partial before failure" }
                }
                if code == "provider-context-exceeded" {
                    let settlement = try NativeRuntimeContextSettlement(
                        charges: [], cleanupConfirmed: true, estimatedInputTokens: 16
                    )
                    await runtime.emit(.contextSettled(settlement), requestID: request.requestID)
                }
                await runtime.fail(.runtimeFailure(code: code, message: credential, provider: details), requestID: request.requestID)
                try await eventually { pane.state == .failed }
                try await eventually { await library.drain(threadID: thread.id) }
                let message = try XCTUnwrap(pane.errorMessage)
                XCTAssertTrue(message.contains(expected), "\(kind.rawValue) \(code): \(message)")
                XCTAssertFalse(message.contains(credential))
                let after = try XCTUnwrap(library.thread(id: thread.id))
                XCTAssertEqual(Array(after.messages.dropLast()), before.messages)
                XCTAssertEqual(after.messages.last?.content, "Fixture failure prompt")
                XCTAssertEqual(Array(after.executions.dropLast()), before.executions)
                XCTAssertEqual(after.executions.last?.status, .error)
                XCTAssertTrue(after.toolHistory?.records.isEmpty ?? true)
                let receipt = try JSONEncoder().encode(after)
                XCTAssertFalse(String(decoding: receipt, as: UTF8.self).contains(credential))
                if code == "provider-unreachable" {
                    XCTAssertEqual(after.responseStates.last?.content, "Partial before failure")
                }
                await pane.retire().value
            }
        }
    }

    func testLocalStandaloneAndDurableSendsReserveContextWithoutATurnOutputBudget() async throws {
        for durable in [false, true] {
            let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
            let library = NativeChatLibraryService(ownerID: owner, profile: profile,
                storage: NativeChatThreadMemoryStorage())
            await library.load()
            let thread = try await library.createThread()
            let runtime = NativeChatRuntimeStub()
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime,
                provider: .developerDefault, library: durable ? library : nil)
            if durable { pane.select(threadID: thread.id) }
            pane.draft = "Local synthetic turn"
            XCTAssertTrue(pane.send())
            let request = try await runtime.nextRequest()
            XCTAssertNil(request.maximumTurnOutputTokens)
            XCTAssertEqual(request.maximumOutputTokens, request.contextPolicy?.outputReserveTokens ?? 2_048)
            await runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil),
                requestID: request.requestID)
            try await eventually { pane.state == .idle }
        }
    }

    func testReplyContextReserveCeilingIsCapturedUntilNextSend() async throws {
        for durable in [false, true] {
            let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
            let library = NativeChatLibraryService(ownerID: owner, profile: profile,
                storage: NativeChatThreadMemoryStorage())
            await library.load()
            let thread = try await library.createThread()
            let runtime = NativeChatRuntimeStub()
            var allowance = 2_048
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime,
                provider: .developerDefault,
                configuration: { .init(provider: .developerDefault, maximumTurnOutputTokens: allowance) },
                library: durable ? library : nil)
            if durable { pane.select(threadID: thread.id) }
            pane.draft = "Synthetic captured allowance"
            XCTAssertTrue(pane.send())
            let first = try await runtime.nextRequest()
            XCTAssertNil(first.maximumTurnOutputTokens)
            allowance = 64
            XCTAssertNil(first.maximumTurnOutputTokens)
            await runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil), requestID: first.requestID)
            try await eventually { pane.state == .idle }
            pane.draft = "Synthetic next allowance"
            XCTAssertTrue(pane.send())
            let second = try await runtime.nextRequest(after: first.requestID)
            XCTAssertNil(second.maximumTurnOutputTokens)
            XCTAssertEqual(first.maximumOutputTokens, 2_048, "An admitted request keeps its original reply reserve")
            XCTAssertEqual(second.maximumOutputTokens, 64, "The next request respects the reduced reply context reserve")
            XCTAssertEqual(second.contextPolicy?.outputReserveTokens, 64)
            pane.cancel(); await pane.drain().value
        }
    }

    func testBranchSendCapturesReplyContextReserveWithoutChangingSourceHistory() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Synthetic local retry")])
        let runtime = NativeChatRuntimeStub()
        var allowance = 2_048
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            configuration: { .init(provider: .developerDefault, maximumTurnOutputTokens: allowance) }, library: library)
        pane.select(threadID: source.id)
        let before = try XCTUnwrap(library.thread(id: source.id))
        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        allowance = 64
        let request = try await runtime.nextRequest()
        XCTAssertNil(request.maximumTurnOutputTokens)
        XCTAssertEqual(request.contextPolicy?.outputReserveTokens, 2_048)
        XCTAssertEqual(library.thread(id: source.id), before)
        XCTAssertNotEqual(pane.selectedThreadID, source.id)
        XCTAssertNil(request.workspace)
        pane.cancel(); await pane.drain().value
    }

    func testInvalidOutputAllowanceCannotPublishRetryBranch() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Synthetic invalid allowance")])
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            configuration: { .init(provider: .developerDefault, maximumTurnOutputTokens: 63) }, library: library)
        pane.select(threadID: source.id)
        let before = library.threads
        XCTAssertFalse(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        XCTAssertEqual(library.threads, before)
        XCTAssertEqual(pane.selectedThreadID, source.id)
    }

    func testReasoningSelectionIsCapturedForDurableAndStandaloneSends() async throws {
        for durable in [false, true] {
            let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
            let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
            await library.load()
            let thread = try await library.createThread()
            let runtime = NativeChatRuntimeStub()
            let provider = NativeLocalModelProvider(kind: .codex, providerId: "codex", modelId: "fixture", baseUrl: "")
            let connection = UUID().uuidString
            var effort = "high"
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
                configuration: { .init(provider: provider, subscriptionConnectionID: connection, reasoningEffort: effort) },
                library: durable ? library : nil)
            if durable { pane.select(threadID: thread.id) }
            pane.draft = "First synthetic turn"
            XCTAssertTrue(pane.send())
            let first = try await runtime.nextRequest()
            XCTAssertNil(first.maximumTurnOutputTokens)
            effort = "low"
            XCTAssertEqual(first.reasoningEffort, "high")
            await runtime.emit(.completed(text: "First answer", finishReason: "stop", usage: nil), requestID: first.requestID)
            try await eventually { pane.state == .idle }
            pane.draft = "Second synthetic turn"
            XCTAssertTrue(pane.send())
            let second = try await runtime.nextRequest(after: first.requestID)
            XCTAssertEqual(second.reasoningEffort, "low")
            XCTAssertNil(second.maximumTurnOutputTokens)
            XCTAssertEqual(second.subscriptionConnectionID, first.subscriptionConnectionID)
            XCTAssertEqual(first.reasoningEffort, "high")
            pane.cancel(); await pane.drain().value
        }
    }

    func testRetryCapturesReasoningWithoutChangingSourceHistory() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Synthetic retry")])
        let runtime = NativeChatRuntimeStub()
        let provider = NativeLocalModelProvider(kind: .codex, providerId: "codex", modelId: "fixture", baseUrl: "")
        let connection = UUID().uuidString
        var effort = "high"
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
            configuration: { .init(provider: provider, subscriptionConnectionID: connection, reasoningEffort: effort) },
            library: library)
        pane.select(threadID: source.id)
        let before = try XCTUnwrap(library.thread(id: source.id))
        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        effort = "low"
        let request = try await runtime.nextRequest()
        XCTAssertEqual(request.reasoningEffort, "high")
        XCTAssertEqual(library.thread(id: source.id), before)
        XCTAssertNotEqual(pane.selectedThreadID, source.id)
        pane.cancel(); await pane.drain().value
    }

    func testRuntimeCleanupPresentationNamesTheStateAndLastAgentAction() {
        let pending = NativeChatRuntimeCleanupPresentation(
            state: .pending,
            lastToolActivity: "runCommand · calculator"
        )
        XCTAssertEqual(pending.headline, "Waiting for model run cleanup")
        XCTAssertEqual(pending.lastToolActivity, "runCommand · calculator")
        XCTAssertEqual(
            pending.detail,
            NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription
        )

        let unknown = NativeChatRuntimeCleanupPresentation(
            state: .ownershipUnknown,
            lastToolActivity: "runCommand · calculator"
        )
        XCTAssertEqual(unknown.headline, "Could not verify model run cleanup")
        XCTAssertEqual(
            unknown.detail,
            NativeChatLibraryServiceError.runtimeCleanupUnknown.localizedDescription
        )
        XCTAssertNotEqual(unknown.headline, pending.headline)
    }

    func testFileAssistanceSkipsBrowserTargetCapture() async throws {
        let owner = LocalProfileID()
        let profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner,
            profile: profile,
            storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let thread = try await library.createThread()
        let runtime = NativeChatRuntimeStub()
        let budget = ProjectResourceBudget()
        let windowID = UUID()
        let chatPaneID = UUID()
        let editorPaneID = UUID()
        let window = EditorWindowStore(windowID: windowID, budget: budget)
        let editor = try window.ensurePane(paneID: editorPaneID)
        let buffer = try editor.createUntitledDraft()
        try buffer.session.replaceText("before")
        let assistance = NativeFileAssistanceStore(
            windowID: windowID,
            paneID: chatPaneID,
            budget: budget
        )
        var browserTargetCaptures = 0
        let pane = NativeChatPaneStore(
            paneID: chatPaneID,
            runtime: runtime,
            provider: .developerDefault,
            browserBinding: {
                browserTargetCaptures += 1
                throw NativeRuntimeError.invalidRequest("unavailable browser")
            },
            library: library,
            fileAssistance: assistance
        )
        pane.select(threadID: thread.id)
        try assistance.capture(
            scope: pane.assistanceScope,
            editorWindow: window,
            editorPaneID: editorPaneID,
            mode: .replace,
            ownerIsCurrent: { true }
        )

        pane.draft = "Propose the edit"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()

        XCTAssertNotNil(request.fileAssistance)
        XCTAssertNil(request.browserBinding)
        XCTAssertNil(request.browser)
        XCTAssertEqual(
            browserTargetCaptures,
            0,
            "A file-assistance send must not capture browser authority that the request cannot encode"
        )

        pane.cancel()
        await pane.drain().value
        assistance.invalidate()
    }

    func test74WEmptyFileAssistanceFailureRequiresRecaptureWithoutBranchOrDispatch() async throws {
        let owner = LocalProfileID()
        let profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner,
            profile: profile,
            storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let thread = try await library.createThread()
        let runtime = NativeChatRuntimeStub()
        let budget = ProjectResourceBudget()
        let windowID = UUID()
        let chatPaneID = UUID()
        let editorPaneID = UUID()
        let window = EditorWindowStore(windowID: windowID, budget: budget)
        let editor = try window.ensurePane(paneID: editorPaneID)
        let buffer = try editor.createUntitledDraft()
        try buffer.session.replaceText("before")
        let assistance = NativeFileAssistanceStore(
            windowID: windowID,
            paneID: chatPaneID,
            budget: budget
        )
        var browserTargetCaptures = 0
        let pane = NativeChatPaneStore(
            paneID: chatPaneID,
            runtime: runtime,
            provider: .developerDefault,
            browserBinding: {
                browserTargetCaptures += 1
                throw NativeRuntimeError.invalidRequest("unavailable browser")
            },
            library: library,
            fileAssistance: assistance
        )
        pane.select(threadID: thread.id)
        try assistance.capture(
            scope: pane.assistanceScope,
            editorWindow: window,
            editorPaneID: editorPaneID,
            mode: .replace,
            ownerIsCurrent: { true }
        )

        pane.draft = "Propose the edit"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()

        XCTAssertNotNil(request.fileAssistance)
        XCTAssertNil(request.browserBinding)
        XCTAssertNil(request.browser)
        XCTAssertEqual(
            browserTargetCaptures,
            0,
            "A file-assistance send must not capture browser authority that the request cannot encode"
        )

        await runtime.fail(.runtimeFailure(code: "provider-unavailable", message: "private fixture",
            provider: try .init(httpStatus: 503, providerCode: nil, providerOutputObserved: false)), requestID: request.requestID)
        try await eventually { pane.state == .failed && library.canStartRun(threadID: thread.id) }
        await pane.drain().value
        assistance.invalidate()
        XCTAssertEqual(library.thread(id: thread.id)?.executions.last?.failureCode, .providerFailedWithoutReplayableContext)
        XCTAssertTrue(pane.canRetryLastResponse)
        pane.requestRetry()
        await pane.drain().value
        XCTAssertEqual(pane.selectedThreadID, thread.id)
        XCTAssertEqual(library.threads.count, 1)
        let count = await runtime.requestCount()
        XCTAssertEqual(count, 1)
        XCTAssertTrue(pane.errorMessage?.contains("attach the original files") == true)
    }

    func test74XLanFailureWithTransientFileContextKeepsRecaptureRefusalWithoutSettingsProof() async throws {
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatPaneProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let runtime = NativeChatRuntimeStub()
        let budget = ProjectResourceBudget()
        let windowID = UUID(), chatPaneID = UUID(), editorPaneID = UUID()
        let window = EditorWindowStore(windowID: windowID, budget: budget)
        let editor = try window.ensurePane(paneID: editorPaneID)
        let buffer = try editor.createUntitledDraft()
        try buffer.session.replaceText("synthetic transient context")
        let assistance = NativeFileAssistanceStore(windowID: windowID, paneID: chatPaneID, budget: budget)
        let pane = NativeChatPaneStore(paneID: chatPaneID, runtime: runtime,
            provider: .developerDefault, library: library, fileAssistance: assistance)
        pane.select(threadID: thread.id)
        try assistance.capture(scope: pane.assistanceScope, editorWindow: window, editorPaneID: editorPaneID,
            mode: .replace, ownerIsCurrent: { true })
        pane.draft = "Propose the edit"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        XCTAssertNotNil(request.fileAssistance)
        let details = try NativeProviderFailureDetails(httpStatus: nil, providerCode: nil,
            providerOutputObserved: false, transportCode: "EHOSTUNREACH", localNetworkEndpoint: true)
        await runtime.fail(.runtimeFailure(code: "provider-connection-failed-before-request",
            message: "PRIVATE_BODY_TOKEN", provider: details), requestID: request.requestID)
        try await eventually { pane.state == .failed && library.canStartRun(threadID: thread.id) }
        await pane.drain().value
        let execution = try XCTUnwrap(library.thread(id: thread.id)?.executions.last)
        XCTAssertEqual(execution.failureCode, .providerFailedWithoutReplayableContext)
        XCTAssertNil(execution.failureDiagnostic?.localNetworkEndpoint)
        XCTAssertTrue(pane.canRetryLastResponse)
        XCTAssertFalse(pane.transcriptItems.contains {
            if case .terminal(_, let presentation) = $0 { return presentation.localNetworkSettingsAvailable }
            return false
        })
        assistance.invalidate()
        await pane.retire().value
    }

    func testFileAssistancePreflightKeepsPromptContextAndDurableThreadUntouched() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let budget = ProjectResourceBudget(), windowID = UUID(), chatPaneID = UUID(), editorPaneID = UUID()
        let window = EditorWindowStore(windowID: windowID, budget: budget)
        let editor = try window.ensurePane(paneID: editorPaneID)
        let buffer = try editor.createUntitledDraft()
        try buffer.session.replaceText(String(repeating: "\u{1}", count: 16_384))
        let assistance = NativeFileAssistanceStore(windowID: windowID, paneID: chatPaneID, budget: budget)
        let pane = NativeChatPaneStore(paneID: chatPaneID, runtime: runtime, provider: .developerDefault,
            library: library, fileAssistance: assistance)
        pane.select(threadID: thread.id)
        try assistance.capture(scope: pane.assistanceScope, editorWindow: window, editorPaneID: editorPaneID,
            mode: .replace, ownerIsCurrent: { true })
        pane.draft = "keep this prompt"
        let generation = library.generation
        XCTAssertFalse(pane.send())
        XCTAssertEqual(pane.draft, "keep this prompt")
        XCTAssertNotNil(assistance.contextPresentation)
        XCTAssertEqual(library.generation, generation)
        XCTAssertEqual(library.thread(id: thread.id)?.messages.count, 0)
        XCTAssertEqual(library.thread(id: thread.id)?.executions.count, 0)
        let requests = await runtime.requestCount(); XCTAssertEqual(requests, 0)
        assistance.invalidate()
        XCTAssertEqual(budget.snapshot().count(.retainedFileAssistanceByte), 0)
    }

    func testPlainPreflightBeforeComposerClearAndDurableInsertion() async throws {
        for durable in [false, true] {
            let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
            let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
            await library.load(); let thread = try await library.createThread()
            let runtime = NativeChatRuntimeStub()
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault, library: durable ? library : nil)
            if durable { pane.select(threadID: thread.id) }
            let prompt = String(repeating: "🪐", count: 16_000)
            pane.draft = prompt
            XCTAssertFalse(pane.send())
            XCTAssertEqual(pane.draft, prompt); XCTAssertTrue(pane.messages.isEmpty)
            XCTAssertTrue(try XCTUnwrap(library.thread(id: thread.id)).executions.isEmpty)
            let requests = await runtime.requestCount(); XCTAssertEqual(requests, 0)
        }
    }

    func testProposalOnlyCompletionPublishesAfterDurabilityAndRefusesCancelStaleOrStorageFailure() async throws {
        for outcome in ["success", "cancel", "changed", "failure"] {
            let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
            let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
            await library.load(); let thread = try await library.createThread()
            let budget = ProjectResourceBudget(), windowID = UUID(), chatPaneID = UUID(), editorPaneID = UUID()
            let window = EditorWindowStore(windowID: windowID, budget: budget)
            let editor = try window.ensurePane(paneID: editorPaneID), buffer = try editor.createUntitledDraft()
            try buffer.session.replaceText("before")
            let assistance = NativeFileAssistanceStore(windowID: windowID, paneID: chatPaneID, budget: budget)
            let runtime = NativeChatRuntimeStub()
            let pane = NativeChatPaneStore(paneID: chatPaneID, runtime: runtime, provider: .developerDefault,
                library: library, fileAssistance: assistance)
            pane.select(threadID: thread.id)
            try assistance.capture(scope: pane.assistanceScope, editorWindow: window, editorPaneID: editorPaneID,
                mode: .replace, ownerIsCurrent: { true })
            pane.draft = "propose an edit"; XCTAssertTrue(pane.send())
            let request = try await runtime.nextRequest(), context = try XCTUnwrap(request.fileAssistance)
            if outcome == "failure" { await storage.failNext(.completeExecution, with: .documentTooLarge) }
            else { await storage.holdNext(.completeExecution) }
            await runtime.emit(.fileProposal(text: "", finishReason: "tool-calls", usage: nil,
                proposal: try .init(contextID: context.contextID, mode: .replace, text: "after")), requestID: request.requestID)
            if outcome != "failure" {
                try await eventually { await storage.isHeld() }
                XCTAssertNil(assistance.reviewPresentation)
                XCTAssertEqual(budget.snapshot().count(.retainedFileAssistanceByte), NativeFileAssistanceStore.reservationBytes)
                if outcome == "cancel" { pane.cancel() }
                if outcome == "changed" { try buffer.session.replaceText("newer") }
                await storage.release()
            }
            try await eventually { !pane.isRunning }
            if outcome == "success" {
                XCTAssertNotNil(assistance.reviewPresentation)
                XCTAssertEqual(pane.messages.last?.content, "File proposal ready for review.")
                XCTAssertEqual(pane.messages.last?.fileAssistance, .proposalGenerated)
                let reloaded = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
                await reloaded.load()
                let restartedAssistance = NativeFileAssistanceStore(windowID: windowID, paneID: chatPaneID, budget: budget)
                let restarted = NativeChatPaneStore(paneID: chatPaneID, runtime: NativeChatRuntimeStub(), provider: .developerDefault,
                    library: reloaded, fileAssistance: restartedAssistance)
                restarted.select(threadID: thread.id)
                XCTAssertEqual(restarted.messages.last?.fileAssistance, .proposalGenerated)
                XCTAssertNil(restartedAssistance.reviewPresentation)
                let requestBytes = try JSONEncoder().encode(try XCTUnwrap(reloaded.thread(id: thread.id)))
                XCTAssertFalse(String(decoding: requestBytes, as: UTF8.self).contains(context.contextID))
                XCTAssertFalse(String(decoding: requestBytes, as: UTF8.self).contains("\"after\""))
            } else {
                XCTAssertNil(assistance.reviewPresentation, outcome)
                if outcome == "failure" {
                    XCTAssertEqual(pane.draft, "propose an edit")
                    XCTAssertNotNil(assistance.contextPresentation)
                    XCTAssertFalse(try XCTUnwrap(library.thread(id: thread.id)).messages.contains { $0.fileAssistance != nil })
                }
            }
            XCTAssertEqual(buffer.document.text, outcome == "changed" ? "newer" : "before")
            assistance.invalidate()
            await pane.drain().value
        }
    }

    func testUnrequestedProposalAndCancelledVolatileRunNeverMakeReview() async throws {
        let runtime = NativeChatRuntimeStub(), pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault)
        pane.draft = "ordinary chat"; XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.fileProposal(text: "", finishReason: "stop", usage: nil,
            proposal: try .init(contextID: UUID().uuidString.lowercased(), mode: .create, text: "", suggestedName: "new.swift")), requestID: request.requestID)
        try await eventually { pane.state == .failed }
        XCTAssertEqual(pane.messages.count, 1)
    }

    func testCommittedMarkerCannotBeRemovedByReplayingItsMutationID() async throws {
        let owner = LocalProfileID(), date = Date(timeIntervalSince1970: 10)
        let thread = try NativeChatThreadRecord(createdAt: date)
        let storage = NativeChatThreadMemoryStorage(document: try NativeChatLibraryDocument(ownerID: owner, threads: [thread]))
        let messageID = UUID(), mutationID = try NativeChatMutationID(sequence: 1)
        let marked = try NativeChatMessageRecord(id: messageID, role: .assistant, content: "summary", createdAt: date, fileAssistance: .proposalGenerated)
        let plain = try NativeChatMessageRecord(id: messageID, role: .assistant, content: "summary", createdAt: date)
        let mutation = NativeChatStorageMutation.append(threadID: thread.id, expectedThreadRevision: 1,
            message: marked, updatedAt: date, expectedGeneration: 0)
        _ = try await storage.mutate(ownerID: owner, mutationID: mutationID, mutation: mutation)
        let replay = try await storage.mutate(ownerID: owner, mutationID: mutationID, mutation: mutation)
        XCTAssertTrue(replay.replayed)
        do {
            _ = try await storage.mutate(ownerID: owner, mutationID: mutationID,
                mutation: .append(threadID: thread.id, expectedThreadRevision: 1, message: plain, updatedAt: date, expectedGeneration: 0))
            XCTFail("Changed marker replay accepted")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        let loaded = try await storage.load(ownerID: owner)
        XCTAssertEqual(loaded.threads.first?.messages.first?.fileAssistance, .proposalGenerated)
    }

    func testFileMarkerChangesCurrentDigestAndCannotUseLegacyReceiptPayload() throws {
        let threadID = UUID(), messageID = UUID(), date = Date(timeIntervalSince1970: 10)
        let plain = try NativeChatMessageRecord(id: messageID, role: .assistant, content: "summary", createdAt: date)
        let marked = try NativeChatMessageRecord(id: messageID, role: .assistant, content: "summary", createdAt: date, fileAssistance: .proposalGenerated)
        let a = NativeChatStorageMutation.append(threadID: threadID, expectedThreadRevision: 1, message: plain, updatedAt: date, expectedGeneration: 1)
        let b = NativeChatStorageMutation.append(threadID: threadID, expectedThreadRevision: 1, message: marked, updatedAt: date, expectedGeneration: 1)
        XCTAssertNotEqual(try a.payloadDigest(digestSchemaVersion: .currentV3), try b.payloadDigest(digestSchemaVersion: .currentV3))
        XCTAssertThrowsError(try b.payloadDigest(digestSchemaVersion: .legacyV1))
    }


    func testMonthlyUsageBlocksNextSendWithoutStoppingAcceptedReply() async throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let usage = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await usage.load()
        XCTAssertTrue(usage.isLoaded)
        try await usage.setPolicy(.init(requestLimit: 1))
        let provider = NativeLocalModelProvider.developerDefault
        let runtime = NativeChatRuntimeStub()
        let chat = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider)
        chat.standaloneModelUsage = usage
        chat.draft = "First fixture"
        XCTAssertTrue(chat.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.accepted, requestID: request.requestID)
        await runtime.emit(.delta("Synthetic"), requestID: request.requestID)
        try await eventually { chat.streamingResponse == "Synthetic" }

        let other = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider)
        other.standaloneModelUsage = usage
        other.draft = "Second fixture stays"
        XCTAssertFalse(other.canSend)
        XCTAssertFalse(other.send())
        XCTAssertEqual(other.draft, "Second fixture stays")
        XCTAssertTrue(other.errorMessage?.hasPrefix("Monthly limit reached") == true)
        XCTAssertTrue(chat.isRunning)

        await runtime.emit(.completed(text: "Synthetic result", finishReason: "stop",
            usage: try NativeRuntimeTokenUsage(inputTokens: 19)), requestID: request.requestID)
        try await eventually { chat.state == .idle }
        XCTAssertEqual(chat.messages.last?.content, "Synthetic result")
        XCTAssertEqual(usage.currentMonth.requests, 1)
        XCTAssertEqual(usage.currentMonth.reportedInputTokens, 19)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 1)
    }

    func testMonthlyUsageMetersInvokedSummaryButSkipsUnstartedReservation() async throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let usage = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await usage.load()
        XCTAssertTrue(usage.isLoaded)
        let runtime = NativeChatRuntimeStub()
        let chat = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault)
        chat.standaloneModelUsage = usage
        let request = try NativeRuntimeGenerateRequest(prompt: "Synthetic input", provider: .developerDefault)
        let reported = try NativeRuntimeContextCharge(reservedInputTokens: 8_192, reservedOutputTokens: 512,
            reported: NativeRuntimeTokenUsage(inputTokens: 15), estimatedInputTokens: 11)
        let estimated = try NativeRuntimeContextCharge(reservedInputTokens: 8_192, reservedOutputTokens: 512,
            estimatedInputTokens: 13)
        let unstarted = try NativeRuntimeContextCharge(reservedInputTokens: 8_192, reservedOutputTokens: 512)
        let settlement = try NativeRuntimeContextSettlement(charges: [reported, estimated, unstarted], cleanupConfirmed: true)
        let stream = chat.meteredEvents(request) {
            AsyncThrowingStream { continuation in
                continuation.yield(.accepted)
                continuation.yield(.contextSettled(settlement))
                continuation.yield(.completed(text: "Fixture", finishReason: "stop", usage: nil))
                continuation.finish()
            }
        }
        for try await _ in stream {}
        XCTAssertEqual(usage.currentMonth.requests, 3)
        XCTAssertEqual(usage.currentMonth.reportedInputTokens, 15)
        XCTAssertEqual(usage.currentMonth.estimatedInputTokens, request.estimatedUsageInputTokens + 13)
    }

    func testSuccessfulSendClearsDraftStreamsAndStoresFinalMessages() async throws {
        let runtime = NativeChatRuntimeStub()
        let store = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault)
        store.draft = "  Hello  "
        XCTAssertTrue(store.send())
        let request = try await runtime.nextRequest()
        XCTAssertEqual(request.prompt, "Hello")
        XCTAssertEqual(request.history, [])
        XCTAssertEqual(store.draft, "")
        XCTAssertEqual(store.messages.map(\.content), ["Hello"])
        await runtime.emit(.accepted, requestID: request.requestID)
        await runtime.emit(.delta("Hi"), requestID: request.requestID)
        try await eventually { store.streamingResponse == "Hi" }
        await runtime.emit(.completed(text: "Hi there", finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { store.state == .idle }
        XCTAssertEqual(store.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(store.messages.map(\.content), ["Hello", "Hi there"])
        XCTAssertEqual(store.streamingResponse, "")
    }

    func testDuplicatePaneStoresKeepDraftMessagesAndFailuresIndependent() async throws {
        let firstRuntime = NativeChatRuntimeStub(), secondRuntime = NativeChatRuntimeStub()
        let first = NativeChatPaneStore(paneID: UUID(), runtime: firstRuntime, provider: .developerDefault)
        let second = NativeChatPaneStore(paneID: UUID(), runtime: secondRuntime, provider: .developerDefault)
        first.draft = "first"
        second.draft = "second"
        XCTAssertTrue(first.send())
        let firstRequest = try await firstRuntime.nextRequest()
        await firstRuntime.fail(.runtimeFailure(code: "provider-failure", message: "Provider unavailable"),
                                requestID: firstRequest.requestID)
        try await eventually { first.state == .failed }
        XCTAssertEqual(first.errorMessage, "Fusion stopped this turn because the model request failed.")
        XCTAssertEqual(second.state, .idle)
        XCTAssertEqual(second.draft, "second")
        XCTAssertTrue(second.messages.isEmpty)
    }

    func testCodexClosedDiagnosticSurvivesActualPaneFailurePresentation() async throws {
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault)
        pane.draft = "Safe diagnostic prompt"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let failure = try XCTUnwrap(NativeCodexChatRuntime.failure(
            NativeCodexTransportError.textProtocolRejected(.threadRoots)
        ) as? NativeRuntimeError)
        await runtime.fail(failure, requestID: request.requestID)
        try await eventually { pane.state == .failed }
        XCTAssertEqual(pane.errorMessage, NativeCodexTextDiagnostic.threadRoots.message)

        let untrusted = "codex-text-secret-vendor-payload"
        XCTAssertFalse(NativeRuntimeFailurePresentation.message(code: untrusted).contains("secret-vendor-payload"))
        XCTAssertEqual(NativeRuntimeFailurePresentation.message(code: untrusted),
                       "Fusion stopped this turn because the model request failed.")
    }

    func testSubscriptionFailureBannerNamesTheConnection() {
        struct WireFailure: Error {}
        let providers: [(NativeLocalProviderKind, String)] = [(.codex, "Codex"), (.claude, "Claude Code")]
        for (provider, name) in providers {
            XCTAssertEqual(NativeChatPaneStore.responseFailureMessage(WireFailure(), provider: provider),
                           "The \(name) request failed.")
            XCTAssertEqual(NativeChatPaneStore.responseFailureMessage(NativeRuntimeError.malformedResponse, provider: provider),
                           "Fusion could not read the \(name) response.")
            XCTAssertEqual(NativeChatPaneStore.responseFailureMessage(NativeRuntimeError.foreignSession, provider: provider),
                           "Fusion could not match the \(name) response to this chat.")
        }
    }

    func testClaudeProviderFailureKeepsUnfinishedTextAcrossReloadWithoutReplay() async throws {
        let fixture = try ChatTransferFolderFixture()
        defer { fixture.remove() }
        let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: fixture.owner)
        let library = NativeChatLibraryService(ownerID: fixture.owner, profile: ChatCleanupTestProfile(fixture.owner), storage: storage)
        await library.load()
        let sibling = try await library.createThread()
        let seed = NativeChatRunOwner(paneID: UUID(), threadID: sibling.id, selectionGeneration: 1, requestID: "seed-tool-history")
        try library.reserveRun(seed)
        _ = try await library.beginExecution(prompt: "Synthetic earlier inspection", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: seed)
        let tool = try await library.beginToolCall(owner: seed, callID: "seed-read", toolName: "readFile")
        _ = try await library.recordToolOutcome(owner: seed, callID: tool.callID,
            outcome: NativeChatToolOutcome(status: .completed, observedAtMilliseconds: tool.requestedAtMilliseconds,
                output: NativeChatToolOutput(observedUTF8: "Synthetic source text")))
        _ = try await library.resolveToolDelivery(owner: seed, callID: tool.callID, delivery: .delivered)
        _ = try await library.completeExecution(text: "Synthetic inspection complete", finishReason: "stop", usage: nil, owner: seed)
        library.releaseRun(seed)
        let preservedSibling = try XCTUnwrap(library.thread(id: sibling.id))
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library)
        pane.select(threadID: thread.id)
        pane.draft = "Synthetic server-failure check"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta("Keep this unfinished answer."), requestID: request.requestID)
        try await eventually { pane.streamingResponse == "Keep this unfinished answer." }
        let errorText = "Synthetic Claude API error shown in the originating chat."
        let failure = NativeClaudeReportedAPIError(failure: NativeClaudeTextFailure.providerResult.error,
                                                   content: [["type": "text", "text": errorText]])
        await runtime.fail(failure, requestID: request.requestID)
        try await eventually { pane.state == .failed }
        await pane.drain().value
        let drained = await library.drain(threadID: thread.id)
        XCTAssertTrue(drained)
        XCTAssertEqual(pane.errorMessage, errorText)
        XCTAssertTrue(pane.isRetryLastResponseAvailable)
        let saved = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(saved.messages.map(\.role), [.user])
        XCTAssertEqual(saved.executions.map(\.status), [.error])
        XCTAssertEqual(saved.executions.first?.failureCode, .providerFailure)
        XCTAssertNil(saved.executions.first?.assistantMessageID)
        XCTAssertTrue(pane.transcriptItems.contains {
            if case .unfinished(_, let presentation) = $0 { return presentation.content == "Keep this unfinished answer." }
            return false
        })
        let bytes = try fixture.rootBytes()
        XCTAssertFalse(bytes.values.contains { String(decoding: $0, as: UTF8.self).contains(errorText) })
        let reloaded = NativeChatLibraryService(ownerID: fixture.owner,
            profile: ChatCleanupTestProfile(fixture.owner), storage: storage)
        await reloaded.load()
        try await reloaded.hydrateFolderThread(thread.id)
        try await reloaded.hydrateFolderThread(sibling.id)
        let untouchedRuntime = NativeChatRuntimeStub()
        let restored = NativeChatPaneStore(paneID: UUID(), runtime: untouchedRuntime, provider: .developerDefault, library: reloaded)
        restored.select(threadID: thread.id)
        XCTAssertEqual(reloaded.thread(id: thread.id), saved)
        XCTAssertEqual(reloaded.thread(id: sibling.id), preservedSibling)
        XCTAssertEqual(restored.transcriptItems, pane.transcriptItems)
        XCTAssertEqual(try fixture.rootBytes(), bytes)
        let requests = await untouchedRuntime.requestCount()
        XCTAssertEqual(requests, 0)
    }

    func testInvalidRequestAssociatedPayloadNeverReachesPaneOrTranscriptPresentation() async throws {
        let secret = "UNTRUSTED-INVALID-REQUEST-PAYLOAD-9F3B"
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault
        )
        pane.draft = "Safe prompt"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.fail(.invalidRequest(secret), requestID: request.requestID)
        try await eventually { pane.state == .failed }

        XCTAssertEqual(pane.errorMessage, "Fusion could not start this local model request.")
        let visibleAndAccessible = ([pane.errorMessage].compactMap { $0 } + pane.transcriptItems.compactMap {
            switch $0 {
            case .message(let message, let metadata):
                message.content + (metadata?.displayText ?? "") + (metadata?.accessibilityLabel ?? "")
            case .toolHistory(_, let rows):
                rows.map(\.accessibilityLabel).joined(separator: " ")
            case .terminal(_, let presentation):
                presentation.title + presentation.accessibilityLabel
            case .skills(_, let uses):
                uses.map(\.name).joined(separator: " ")
            case .unfinished(_, let presentation):
                presentation.title + presentation.content + presentation.detail + presentation.providerText + presentation.modelText
            case .previousAttempts(_, let attempts):
                attempts.map { [$0.status, $0.text, $0.reasoning].compactMap { $0 }.joined(separator: " ") }
                    .joined(separator: " ")
            }
        }).joined(separator: " ")
        XCTAssertFalse(visibleAndAccessible.contains(secret))
        XCTAssertFalse(visibleAndAccessible.contains(request.requestID))
    }

    func testSecondTurnCarriesBoundedRolePreservingHistory() async throws {
        let runtime = NativeChatRuntimeStub()
        let store = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault)
        store.draft = "one"; XCTAssertTrue(store.send())
        let first = try await runtime.nextRequest()
        await runtime.emit(.accepted, requestID: first.requestID)
        await runtime.emit(.completed(text: "two", finishReason: nil, usage: nil), requestID: first.requestID)
        try await eventually { store.state == .idle }
        store.draft = "three"; XCTAssertTrue(store.send())
        let second = try await runtime.nextRequest(after: first.requestID)
        XCTAssertEqual(second.history, [
            .init(role: .user, content: "one"), .init(role: .assistant, content: "two"),
        ])
        XCTAssertEqual(second.prompt, "three")
    }

    func testCancelStopsOnlyCurrentPaneRequestAndAllowsRetry() async throws {
        let beforeRecord = expectation(description: "Cancel entered the stub before recording its request ID")
        let afterRecord = expectation(description: "Cancel recorded its request ID and is still held")
        let before = ChatPaneAsyncGate(entry: beforeRecord)
        let after = ChatPaneAsyncGate(entry: afterRecord)
        let arrivals = ["original", "other pane", "retry"].map { expectation(description: "Stub received the \($0) request") }
        let runtime = NativeChatRuntimeStub(beforeCancellationRecord: before, cancellationGate: after,
                                           requestArrivals: arrivals)
        let store = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault)
        let other = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault)
        addTeardownBlock {
            await before.release()
            await after.release()
            await store.retire().value
            await other.retire().value
        }

        func receiveRequest(at index: Int) async throws -> NativeRuntimeGenerateRequest {
            await fulfillment(of: [arrivals[index]], timeout: 2)
            let requests = await runtime.receivedRequests()
            XCTAssertEqual(requests.count, index + 1)
            return try XCTUnwrap(requests.dropFirst(index).first)
        }

        func waitForSettlement(of pane: NativeChatPaneStore) async {
            let settled = expectation(description: "The pane's standalone producer and cleanup have settled")
            @MainActor @Sendable func observe(_ pane: NativeChatPaneStore) {
                if pane.state == .idle && pane.runtimeCleanupPresentation == nil {
                    settled.fulfill()
                    return
                }
                withObservationTracking {
                    _ = pane.state
                    _ = pane.runtimeCleanupPresentation
                } onChange: { [weak pane] in
                    Task { @MainActor in
                        if let pane { observe(pane) }
                    }
                }
            }
            observe(pane)
            await fulfillment(of: [settled], timeout: 2)
        }

        store.draft = "cancel me"
        guard store.send() else { return XCTFail("Expected the original request to send") }
        let request = try await receiveRequest(at: 0)
        other.draft = "other pane"
        guard other.send() else { return XCTFail("Expected the other pane to send") }
        let unrelated = try await receiveRequest(at: 1)
        XCTAssertNotEqual(unrelated.requestID, request.requestID)

        store.cancel()
        await fulfillment(of: [beforeRecord], timeout: 2)
        XCTAssertEqual(store.state, .idle)
        XCTAssertEqual(store.errorMessage, "You stopped this reply.")
        let beforeCancellation = await runtime.cancelledIDs()
        XCTAssertTrue(beforeCancellation.isEmpty)

        store.draft = "retry"
        XCTAssertEqual(store.runtimeCleanupPresentation?.state, .pending)
        XCTAssertFalse(store.canSend)
        XCTAssertFalse(store.send())
        XCTAssertEqual(store.draft, "retry")
        XCTAssertEqual(other.state, .running(requestID: unrelated.requestID))

        await before.release()
        await fulfillment(of: [afterRecord], timeout: 2)
        let cancelled = await runtime.cancelledIDs()
        XCTAssertEqual(cancelled, [request.requestID])
        XCTAssertEqual(store.runtimeCleanupPresentation?.state, .pending)
        XCTAssertFalse(store.canSend)
        XCTAssertFalse(store.send())
        XCTAssertEqual(store.draft, "retry")
        XCTAssertEqual(other.state, .running(requestID: unrelated.requestID))

        await after.release()
        await waitForSettlement(of: store)
        let requestsBeforeRetry = await runtime.requestCount()
        XCTAssertEqual(requestsBeforeRetry, 2)
        XCTAssertTrue(store.canSend)
        guard store.send() else { return XCTFail("Expected the retry to send after cleanup") }
        let retry = try await receiveRequest(at: 2)
        XCTAssertNotEqual(retry.requestID, request.requestID)
        XCTAssertNotEqual(retry.requestID, unrelated.requestID)
        XCTAssertEqual(retry.prompt, "retry")

        await runtime.emit(.completed(text: "Other pane finished", finishReason: nil, usage: nil),
                           requestID: unrelated.requestID)
        await runtime.emit(.completed(text: "Retry finished", finishReason: nil, usage: nil), requestID: retry.requestID)
        await waitForSettlement(of: other)
        await waitForSettlement(of: store)
        XCTAssertEqual(other.messages.last?.content, "Other pane finished")
        XCTAssertEqual(store.messages.last?.content, "Retry finished")
        let invocations = await runtime.cancellationInvocationIDs()
        XCTAssertEqual(invocations, [request.requestID])
        let requestIDs = await runtime.receivedRequests().map(\.requestID)
        XCTAssertEqual(requestIDs, [request.requestID, unrelated.requestID, retry.requestID])
    }

    func testRetireRejectsFurtherInputAndCancelsOwnedRun() async throws {
        let runtime = NativeChatRuntimeStub()
        let store = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault)
        store.draft = "work"; XCTAssertTrue(store.send())
        let request = try await runtime.nextRequest()
        store.retire()
        try await eventually { await runtime.cancelledIDs().contains(request.requestID) }
        XCTAssertEqual(store.state, .closed)
        store.draft = "new"
        XCTAssertFalse(store.send())
    }

    func testDurableUserCommitsBeforeRuntimeAndAssistantCommitsBeforePresentation() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)

        await storage.holdNext(.beginExecution)
        pane.draft = "Persist me first"
        XCTAssertTrue(pane.send())
        try await eventually { await storage.isHeld() }
        let requestCountWhileUserCommitHeld = await runtime.requestCount()
        XCTAssertEqual(requestCountWhileUserCommitHeld, 0, "Provider started before the user turn committed")
        XCTAssertTrue(library.thread(id: thread.id)?.messages.isEmpty == true)
        await storage.release()

        let request = try await runtime.nextRequest()
        XCTAssertEqual(library.thread(id: thread.id)?.messages.map(\.content), ["Persist me first"])
        await runtime.emit(.delta("draft"), requestID: request.requestID)
        try await eventually { pane.streamingResponse == "draft" }
        await storage.holdNext(.completeExecution)
        await runtime.emit(.completed(text: "Durable answer", finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { await storage.isHeld() }
        XCTAssertEqual(pane.messages.map(\.content), ["Persist me first"])
        XCTAssertEqual(pane.streamingResponse, "draft", "Completion rendered durably before storage committed")
        await storage.release()

        try await eventually { pane.state == .idle }
        XCTAssertEqual(pane.messages.map(\.content), ["Persist me first", "Durable answer"])
        XCTAssertEqual(library.thread(id: thread.id)?.messages.map(\.content), ["Persist me first", "Durable answer"])
    }

    func testDurableCompletionPersistsExactProviderFinishReasonAndIndependentUsage() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        pane.draft = "Metadata"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()

        await runtime.emit(.delta("Transient only"), requestID: request.requestID)
        try await eventually { pane.streamingResponse == "Transient only" }
        XCTAssertEqual(pane.transcriptItems.count, 1)
        guard case .message(_, let transientMetadata) = pane.transcriptItems[0] else {
            return XCTFail("Expected the durable user message while streaming")
        }
        XCTAssertNil(transientMetadata, "Streaming output must not invent completion metadata")
        let streamingTranscriptRevision = pane.transcriptRevision

        await runtime.emit(.completed(
            text: "Recorded",
            finishReason: "stop",
            usage: try NativeRuntimeTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 42)
        ), requestID: request.requestID)
        try await eventually { pane.state == .idle }

        let saved = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(saved.messages.map(\.content), ["Metadata", "Recorded"])
        let execution = try XCTUnwrap(saved.executions.first)
        XCTAssertEqual(execution.executionID, request.requestID)
        XCTAssertEqual(execution.status, .complete)
        XCTAssertEqual(execution.providerKind, NativeLocalModelProvider.developerDefault.kind.rawValue)
        XCTAssertEqual(execution.providerID, NativeLocalModelProvider.developerDefault.providerId)
        XCTAssertEqual(execution.modelID, NativeLocalModelProvider.developerDefault.modelId)
        XCTAssertEqual(execution.finishReason, "stop")
        XCTAssertEqual(execution.tokenUsage, try NativeChatTokenUsage(
            inputTokens: 12, outputTokens: 7, totalTokens: 42
        ))
        XCTAssertEqual(execution.userMessageID, saved.messages[0].id)
        XCTAssertEqual(execution.assistantMessageID, saved.messages[1].id)
        XCTAssertEqual(pane.transcriptItems.count, 2)
        guard case .message(_, let completedMetadata) = pane.transcriptItems[1] else {
            return XCTFail("Expected the durable assistant presentation")
        }
        XCTAssertEqual(completedMetadata?.totalTokensText, "42 tokens")
        XCTAssertEqual(completedMetadata?.modelText, NativeLocalModelProvider.developerDefault.modelId)
        XCTAssertGreaterThan(pane.transcriptRevision, streamingTranscriptRevision)
    }

    func testDurableCancelAndProviderFailurePersistTerminalExecutionsWithoutAssistants() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let cancelledThread = try await library.createThread()
        let failedThread = try await library.createThread()

        let cancelRuntime = NativeChatRuntimeStub()
        let cancelPane = NativeChatPaneStore(
            paneID: UUID(), runtime: cancelRuntime, provider: .developerDefault, library: library
        )
        cancelPane.select(threadID: cancelledThread.id)
        cancelPane.draft = "Cancel"
        XCTAssertTrue(cancelPane.send())
        _ = try await cancelRuntime.nextRequest()
        let cancellationStartRevision = cancelPane.transcriptRevision
        cancelPane.cancel()
        await cancelPane.drain().value
        try await eventually { await library.drain(threadID: cancelledThread.id) }

        let cancelled = try XCTUnwrap(library.thread(id: cancelledThread.id))
        XCTAssertEqual(cancelled.messages.map(\.role), [.user])
        XCTAssertEqual(cancelled.executions.map(\.status), [.cancelled])
        XCTAssertNil(cancelled.executions[0].assistantMessageID)
        XCTAssertEqual(cancelPane.transcriptItems.map(\.id), [
            .message(cancelled.messages[0].id), .execution(cancelled.executions[0].executionID),
        ])
        guard case .terminal(_, let cancelledPresentation) = cancelPane.transcriptItems[1] else {
            return XCTFail("Expected a durable cancellation row")
        }
        XCTAssertEqual(cancelledPresentation.title, "Cancelled")
        XCTAssertGreaterThan(cancelPane.transcriptRevision, cancellationStartRevision)

        let failureRuntime = NativeChatRuntimeStub()
        let failurePane = NativeChatPaneStore(
            paneID: UUID(), runtime: failureRuntime, provider: .developerDefault, library: library
        )
        failurePane.select(threadID: failedThread.id)
        failurePane.draft = "Fail"
        XCTAssertTrue(failurePane.send())
        let failedRequest = try await failureRuntime.nextRequest()
        let failureStartRevision = failurePane.transcriptRevision
        await failureRuntime.fail(
            .runtimeFailure(code: "private-upstream-text", message: "Provider unavailable"),
            requestID: failedRequest.requestID
        )
        try await eventually { failurePane.state == .failed }
        try await eventually { await library.drain(threadID: failedThread.id) }

        let failed = try XCTUnwrap(library.thread(id: failedThread.id))
        XCTAssertEqual(failed.messages.map(\.role), [.user])
        XCTAssertEqual(failed.executions.map(\.status), [.error])
        XCTAssertEqual(failed.executions[0].failureCode, .providerFailure)
        XCTAssertNil(failed.executions[0].assistantMessageID)
        XCTAssertFalse(String(describing: failed.executions[0]).contains("private-upstream-text"))
        guard case .terminal(_, let failedPresentation) = failurePane.transcriptItems.last else {
            return XCTFail("Expected a durable failure row")
        }
        XCTAssertEqual(failedPresentation.title, "Failed")
        XCTAssertFalse(failedPresentation.accessibilityLabel.contains("private-upstream-text"))
        XCTAssertGreaterThan(failurePane.transcriptRevision, failureStartRevision)
    }

    func testRelaunchAndThreadSwitchRebuildExactIndependentDurableTranscriptItems() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let storage = NativeChatThreadMemoryStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let completedThread = try await library.createThread()
        let failedThread = try await library.createThread()

        let completedRuntime = NativeChatRuntimeStub()
        let completedPane = NativeChatPaneStore(
            paneID: UUID(), runtime: completedRuntime, provider: .developerDefault, library: library
        )
        completedPane.select(threadID: completedThread.id)
        completedPane.draft = "Completed question"
        XCTAssertTrue(completedPane.send())
        let completedRequest = try await completedRuntime.nextRequest()
        await completedRuntime.emit(.completed(
            text: "Completed answer",
            finishReason: "stop",
            usage: try NativeRuntimeTokenUsage(totalTokens: 0)
        ), requestID: completedRequest.requestID)
        try await eventually { completedPane.state == .idle }

        let failedRuntime = NativeChatRuntimeStub()
        let failedPane = NativeChatPaneStore(
            paneID: UUID(), runtime: failedRuntime, provider: .developerDefault, library: library
        )
        failedPane.select(threadID: failedThread.id)
        failedPane.draft = "Failed question"
        XCTAssertTrue(failedPane.send())
        let failedRequest = try await failedRuntime.nextRequest()
        await failedRuntime.fail(
            .runtimeFailure(code: "private-code", message: "Private provider response"),
            requestID: failedRequest.requestID
        )
        try await eventually { failedPane.state == .failed }
        XCTAssertEqual(failedPane.errorMessage, "Fusion stopped this turn because the model request failed.")
        XCTAssertFalse(failedPane.errorMessage?.contains("Private provider response") == true)

        let completedItems = completedPane.transcriptItems
        let failedItems = failedPane.transcriptItems
        XCTAssertNotEqual(completedItems, failedItems)

        let relaunched = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await relaunched.load()
        let firstReloadedPane = NativeChatPaneStore(
            paneID: UUID(), runtime: NativeChatRuntimeStub(), provider: .developerDefault, library: relaunched
        )
        let secondReloadedPane = NativeChatPaneStore(
            paneID: UUID(), runtime: NativeChatRuntimeStub(), provider: .developerDefault, library: relaunched
        )
        firstReloadedPane.select(threadID: completedThread.id)
        secondReloadedPane.select(threadID: failedThread.id)

        XCTAssertEqual(firstReloadedPane.transcriptItems, completedItems)
        XCTAssertEqual(secondReloadedPane.transcriptItems, failedItems)
        firstReloadedPane.select(threadID: failedThread.id)
        XCTAssertEqual(firstReloadedPane.transcriptItems, failedItems)
        XCTAssertEqual(secondReloadedPane.transcriptItems, failedItems)
        firstReloadedPane.select(threadID: completedThread.id)
        XCTAssertEqual(firstReloadedPane.transcriptItems, completedItems)

        let allVisibleText = [completedItems, failedItems].flatMap { items in
            items.compactMap { item -> String? in
                switch item {
                case .message(let message, let metadata):
                    return message.content + (metadata?.displayText ?? "")
                case .toolHistory(_, let rows):
                    return rows.map(\.accessibilityLabel).joined(separator: " ")
                case .terminal(_, let presentation):
                    return presentation.title + presentation.accessibilityLabel
                case .skills(_, let uses):
                    return uses.map(\.name).joined(separator: " ")
                case .unfinished(_, let presentation):
                    return presentation.title + presentation.content + presentation.detail + presentation.providerText + presentation.modelText
                case .previousAttempts(_, let attempts):
                    return attempts.map { [$0.status, $0.text, $0.reasoning].compactMap { $0 }.joined(separator: " ") }
                        .joined(separator: " ")
                }
            }
        }.joined(separator: " ")
        XCTAssertFalse(allVisibleText.contains("private-code"))
        XCTAssertFalse(allVisibleText.contains("Private provider response"))
        XCTAssertFalse(allVisibleText.contains(failedRequest.requestID))
    }

    func testLegacyTwoChatsAndRetryBranchKeepExactOrderAndMetadataAcrossServiceRecreation() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let storage = NativeChatThreadMemoryStorage()
        let clock = ChatPaneAdvancingClock(Date(timeIntervalSince1970: 2_000_000_000))
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage,
            now: { clock.next() })
        await library.load()
        let source = try await library.createThread()
        let sibling = try await library.createThread()
        let sourceRuntime = NativeChatRuntimeStub(), siblingRuntime = NativeChatRuntimeStub()
        let sourcePane = NativeChatPaneStore(paneID: UUID(), runtime: sourceRuntime,
            provider: .developerDefault, library: library)
        let siblingPane = NativeChatPaneStore(paneID: UUID(), runtime: siblingRuntime,
            provider: .developerDefault, library: library)
        sourcePane.select(threadID: source.id)
        siblingPane.select(threadID: sibling.id)

        sourcePane.draft = "First question"
        XCTAssertTrue(sourcePane.send())
        let sourceRequest = try await sourceRuntime.nextRequest()
        await sourceRuntime.emit(.completed(text: "First answer", finishReason: "stop",
            usage: try NativeRuntimeTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 42)),
            requestID: sourceRequest.requestID)
        try await eventually { sourcePane.state == .idle }
        try await eventually { await library.drain(threadID: source.id) }

        siblingPane.draft = "Second question"
        XCTAssertTrue(siblingPane.send())
        let siblingRequest = try await siblingRuntime.nextRequest()
        await siblingRuntime.emit(.completed(text: "Second answer", finishReason: "stop",
            usage: try NativeRuntimeTokenUsage(inputTokens: 5, outputTokens: 3, totalTokens: 19)),
            requestID: siblingRequest.requestID)
        try await eventually { siblingPane.state == .idle }
        try await eventually { await library.drain(threadID: sibling.id) }
        XCTAssertEqual(library.recentThreads.map(\.id), [sibling.id, source.id])

        let sourceBefore = try XCTUnwrap(library.thread(id: source.id))
        let siblingBefore = try XCTUnwrap(library.thread(id: sibling.id))
        XCTAssertTrue(sourcePane.confirmBranch(try XCTUnwrap(sourcePane.makeRetryConfirmation())))
        let branchRequest = try await sourceRuntime.nextRequest(after: sourceRequest.requestID)
        let branchID = try XCTUnwrap(sourcePane.selectedThreadID)
        XCTAssertEqual(branchRequest.prompt, "First question")
        XCTAssertEqual(branchRequest.history, [])
        XCTAssertNil(branchRequest.maximumTurnOutputTokens)
        XCTAssertNotEqual(branchRequest.requestID, sourceRequest.requestID)
        await sourceRuntime.emit(.completed(text: "Revised answer", finishReason: "stop",
            usage: try NativeRuntimeTokenUsage(inputTokens: 8, outputTokens: 9, totalTokens: 31)),
            requestID: branchRequest.requestID)
        try await eventually { sourcePane.state == .idle }
        try await eventually { await library.drain(threadID: branchID) }

        let branchBefore = try XCTUnwrap(library.thread(id: branchID))
        let expectedOrder = [branchID, sibling.id, source.id]
        XCTAssertEqual(library.recentThreads.map(\.id), expectedOrder)
        XCTAssertEqual(library.thread(id: source.id), sourceBefore)
        XCTAssertEqual(library.thread(id: sibling.id), siblingBefore)
        XCTAssertEqual(siblingPane.selectedThreadID, sibling.id)
        XCTAssertEqual(siblingPane.messages.map(\.content), ["Second question", "Second answer"])
        XCTAssertEqual(branchBefore.lineage?.parentThreadID, source.id)
        XCTAssertEqual(branchBefore.messages.map(\.content), ["First question", "Revised answer"])
        XCTAssertEqual(sourceBefore.executions.map(\.executionID), [sourceRequest.requestID])
        XCTAssertEqual(siblingBefore.executions.map(\.executionID), [siblingRequest.requestID])
        XCTAssertEqual(branchBefore.executions.map(\.executionID), [branchRequest.requestID])
        XCTAssertEqual(sourceBefore.executions.map(\.status), [.complete])
        XCTAssertEqual(siblingBefore.executions.map(\.status), [.complete])
        XCTAssertEqual(branchBefore.executions.map(\.status), [.complete])
        XCTAssertEqual(sourceBefore.executions.map(\.tokenUsage), [try NativeChatTokenUsage(
            inputTokens: 12, outputTokens: 7, totalTokens: 42)])
        XCTAssertEqual(siblingBefore.executions.map(\.tokenUsage), [try NativeChatTokenUsage(
            inputTokens: 5, outputTokens: 3, totalTokens: 19)])
        XCTAssertEqual(branchBefore.executions.map(\.tokenUsage), [try NativeChatTokenUsage(
            inputTokens: 8, outputTokens: 9, totalTokens: 31)])

        let branchItems = sourcePane.transcriptItems
        let siblingItems = siblingPane.transcriptItems
        await sourcePane.retire().value
        await siblingPane.retire().value
        let document = try await storage.load(ownerID: owner)
        let recreatedStorage = NativeChatThreadMemoryStorage(document: document)
        let recreated = NativeChatLibraryService(ownerID: owner, profile: profile, storage: recreatedStorage)
        await recreated.load()
        XCTAssertEqual(recreated.recentThreads.map(\.id), expectedOrder)
        XCTAssertEqual(recreated.thread(id: source.id), sourceBefore)
        XCTAssertEqual(recreated.thread(id: sibling.id), siblingBefore)
        XCTAssertEqual(recreated.thread(id: branchID), branchBefore)

        let branchPane = NativeChatPaneStore(paneID: UUID(), runtime: NativeChatRuntimeStub(),
            provider: .developerDefault, library: recreated)
        let restoredSiblingPane = NativeChatPaneStore(paneID: UUID(), runtime: NativeChatRuntimeStub(),
            provider: .developerDefault, library: recreated)
        branchPane.select(threadID: branchID)
        restoredSiblingPane.select(threadID: sibling.id)
        XCTAssertEqual(branchPane.messages.map(\.id), branchBefore.messages.map(\.id))
        XCTAssertEqual(restoredSiblingPane.messages.map(\.id), siblingBefore.messages.map(\.id))
        XCTAssertEqual(branchPane.transcriptItems, branchItems)
        XCTAssertEqual(restoredSiblingPane.transcriptItems, siblingItems)
        await branchPane.retire().value
        await restoredSiblingPane.retire().value
    }

    func testUnavailableTerminalWriteRetriesTheExactMutationIdentityAndPersistsOnce() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        pane.draft = "Retry terminal exactly"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await storage.failNext(.terminalExecution, with: .unavailable)
        await runtime.fail(
            .runtimeFailure(code: "provider-test", message: "provider failed"),
            requestID: request.requestID
        )
        try await eventually { pane.state == .failed }
        await pane.drain().value

        let attempted = await storage.attemptedIDs(for: .terminalExecution)
        let attemptedPayloads = await storage.attemptedPayloadDigests(for: .terminalExecution)
        XCTAssertEqual(attempted.count, 2)
        XCTAssertEqual(attempted.first, attempted.last)
        XCTAssertEqual(attemptedPayloads.count, 2)
        XCTAssertEqual(attemptedPayloads.first, attemptedPayloads.last)
        let persisted = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(persisted.executions.map(\.status), [.error])
        XCTAssertEqual(persisted.messages.map(\.role), [.user])
        XCTAssertNil(persisted.executions.first?.assistantMessageID)
    }

    func testPermanentTerminalFailureRetainsReservationAndMakesQuitDrainFailClosed() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        pane.draft = "Terminal must be durable"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await storage.failEvery(.terminalExecution, with: .unavailable)
        await runtime.fail(
            .runtimeFailure(code: "provider-test", message: "provider failed"),
            requestID: request.requestID
        )
        try await eventually { pane.state == .failed }
        await pane.drain().value

        XCTAssertEqual(
            pane.errorMessage,
            NativeChatLibraryServiceError.terminalPersistenceFailed.localizedDescription
        )
        let stillRunning = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(stillRunning.executions.map(\.status), [.running])
        XCTAssertEqual(stillRunning.messages.map(\.role), [.user])
        XCTAssertNil(stillRunning.executions.first?.assistantMessageID)
        let otherPane = NativeChatPaneStore(
            paneID: UUID(), runtime: NativeChatRuntimeStub(), provider: .developerDefault, library: library
        )
        otherPane.select(threadID: thread.id)
        otherPane.draft = "Must remain excluded"
        XCTAssertFalse(otherPane.send())
        XCTAssertEqual(otherPane.errorMessage, NativeChatLibraryServiceError.threadBusy.localizedDescription)

        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let quitDrain = await preparation.drain()
        XCTAssertFalse(quitDrain)
        XCTAssertEqual(library.state, .shuttingDown)
        preparation.cancel()
        try await eventually {
            await storage.attemptedIDs(for: .terminalExecution).count >= 6
        }
        XCTAssertEqual(library.state, .shuttingDown, "Failed terminal persistence falsely thawed the library")
        let finalReadBack = try await storage.load(ownerID: owner)
        let durableThread = try XCTUnwrap(finalReadBack.threads.first(where: { $0.id == thread.id }))
        XCTAssertEqual(durableThread.executions.map(\.status), [.running])
        XCTAssertEqual(durableThread.messages.map(\.role), [.user])
    }

    func testStopPresentsPermanentTerminalFailureAndKeepsThreadFailClosed() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        pane.draft = "Stop must finish durably"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let partial = String(repeating: "The sample paragraph stays visible after Stop. ", count: 80) + "Last visible sentence."
        await runtime.emit(.delta(partial), requestID: request.requestID)
        try await eventually { pane.displayedStreamingResponse == partial }
        await storage.failEvery(.terminalExecution, with: .unavailable)

        pane.cancel()
        await pane.drain().value

        try await eventually { pane.state == .failed }
        XCTAssertEqual(
            pane.errorMessage,
            NativeChatLibraryServiceError.terminalPersistenceFailed.localizedDescription
        )
        pane.refreshFromLibrary()
        XCTAssertTrue(pane.displayedStreamingResponse == partial,
            "The stopped reply should stay visible while Fusion reports that its final save failed.")
        let durable = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(durable.messages.map(\.role), [.user])
        XCTAssertEqual(durable.executions.map(\.status), [.running])
        XCTAssertNil(durable.executions.first?.assistantMessageID)
        try await eventually {
            library.runtimeCleanupState(threadID: thread.id) == .settled
        }
        let secondPane = NativeChatPaneStore(
            paneID: UUID(), runtime: NativeChatRuntimeStub(), provider: .developerDefault, library: library
        )
        secondPane.select(threadID: thread.id)
        secondPane.draft = "Blocked duplicate"
        XCTAssertFalse(secondPane.send())
        XCTAssertEqual(secondPane.errorMessage, NativeChatLibraryServiceError.threadBusy.localizedDescription)

        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let drained = await preparation.drain()
        XCTAssertFalse(drained)
    }

    func testOldTerminalPersistenceFailureCannotClearNewSelectionRun() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let oldThread = try await library.createThread(), newThread = try await library.createThread()
        let runtime = NativeChatRuntimeStub(finishesOnCancel: false)
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: oldThread.id)
        pane.draft = "Old failing run"
        XCTAssertTrue(pane.send())
        let oldRequest = try await runtime.nextRequest()
        await storage.holdNext(.terminalExecution)
        await runtime.fail(
            .runtimeFailure(code: "provider-test", message: "provider failed"),
            requestID: oldRequest.requestID
        )
        try await eventually { await storage.isHeld() }

        pane.select(threadID: newThread.id)
        pane.draft = "New live run"
        XCTAssertTrue(pane.send())
        let newRequest = try await runtime.nextRequest(after: oldRequest.requestID)
        try await eventually { pane.state == .running(requestID: newRequest.requestID) }
        await storage.failEvery(.terminalExecution, with: .unavailable)
        await storage.release()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(pane.selectedThreadID, newThread.id)
        XCTAssertEqual(pane.state, .running(requestID: newRequest.requestID))
        XCTAssertNil(pane.errorMessage)
        await runtime.emit(
            .completed(text: "New durable answer", finishReason: "stop", usage: nil),
            requestID: newRequest.requestID
        )
        try await eventually { pane.state == .idle }
        XCTAssertEqual(pane.messages.map(\.content), ["New live run", "New durable answer"])
        XCTAssertEqual(library.thread(id: oldThread.id)?.executions.map(\.status), [.running])
    }

    func testTerminalPersistenceFailureCannotTurnRetiredPaneFromClosedToFailed() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub(finishesOnCancel: false)
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        pane.draft = "Close during durable failure"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await storage.holdNext(.terminalExecution)
        await runtime.fail(
            .runtimeFailure(code: "provider-test", message: "provider failed"),
            requestID: request.requestID
        )
        try await eventually { await storage.isHeld() }

        let retiring = pane.retire()
        XCTAssertEqual(pane.state, .closed)
        await storage.failEvery(.terminalExecution, with: .unavailable)
        await storage.release()
        await retiring.value

        XCTAssertEqual(pane.state, .closed)
        XCTAssertNil(pane.errorMessage)
        XCTAssertEqual(library.thread(id: thread.id)?.executions.map(\.status), [.running])
        try await eventually {
            library.runtimeCleanupState(threadID: thread.id) == .settled
        }
        let secondPane = NativeChatPaneStore(
            paneID: UUID(), runtime: NativeChatRuntimeStub(), provider: .developerDefault, library: library
        )
        secondPane.select(threadID: thread.id)
        secondPane.draft = "Still reserved"
        XCTAssertFalse(secondPane.send())
        XCTAssertEqual(secondPane.errorMessage, NativeChatLibraryServiceError.threadBusy.localizedDescription)
    }

    func testAssistantStorageFailureIsVisibleAndNeverPresentedAsDurable() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id); pane.draft = "Question"; XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await storage.failNext(.completeExecution, with: .documentTooLarge)
        await runtime.emit(.completed(text: "Unsaved answer", finishReason: "stop", usage: nil), requestID: request.requestID)

        try await eventually { pane.state == .failed }
        XCTAssertEqual(pane.errorMessage, "The local chat library reached its 4 MiB storage limit.")
        XCTAssertEqual(pane.messages.map(\.content), ["Question"])
        XCTAssertEqual(library.thread(id: thread.id)?.messages.map(\.content), ["Question"])
        XCTAssertEqual(pane.streamingResponse, "")
    }

    func testUserStorageFailureRestoresDraftAndNeverStartsRuntime() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        await storage.failNext(.beginExecution, with: .documentTooLarge)
        pane.draft = "Keep this prompt"

        XCTAssertTrue(pane.send())
        try await eventually { pane.state == .failed }

        XCTAssertEqual(pane.errorMessage, "The local chat library reached its 4 MiB storage limit.")
        XCTAssertEqual(pane.draft, "Keep this prompt")
        XCTAssertTrue(pane.messages.isEmpty)
        XCTAssertTrue(library.thread(id: thread.id)?.messages.isEmpty == true)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0, "A failed user commit must not reach the provider")

        pane.dismissError()
        XCTAssertTrue(pane.send(), "A definitely absent begin must release its same-thread reservation")
        _ = try await runtime.nextRequest()
        pane.cancel()
        await pane.drain().value
        try await eventually { await library.drain(threadID: thread.id) }
        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let drained = await preparation.drain()
        XCTAssertTrue(drained)
    }

    func testUnavailableBeginReadbackRetainsReservationAndMakesQuitFailClosed() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        await storage.failNext(.beginExecution, with: .documentTooLarge)
        await storage.failNextLoad(with: .unavailable)
        pane.draft = "Uncertain readback"

        XCTAssertTrue(pane.send())
        try await eventually { pane.state == .failed }
        XCTAssertEqual(pane.errorMessage, NativeChatLibraryError.documentTooLarge.localizedDescription)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)

        pane.dismissError()
        XCTAssertFalse(pane.send())
        XCTAssertEqual(pane.errorMessage, NativeChatLibraryServiceError.threadBusy.localizedDescription)
        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let drained = await preparation.drain()
        XCTAssertFalse(drained)
    }

    func testAmbiguousCommittedBeginReadbackPersistsExactTerminalBeforeReleasingRun() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        let runtime = NativeChatRuntimeStub()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        defer {
            Task { await storage.release() }
            _ = workspace.finishNativeClose()
        }
        await library.load()
        let thread = try await library.createThread()
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        let paneID = workspace.layout.focusedPaneID
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
        let firstPrompt = "Committed despite unavailable"
        let queuedDraft = " \nDraft while the first write settles e\u{301}\n "
        let nextDraft = " \nRevised draft with  two spaces and e\u{301}\n "
        func primaryAction() -> ChatComposerPrimaryAction {
            ChatComposerPrimaryAction(
                isRunning: pane.isRunning && !pane.canQueueSendAfterCleanup,
                canContinue: pane.canContinueInterruptedResponse, draftIsEmpty: pane.draft.isEmpty,
                canSend: workspace.canSubmitChat(from: paneID),
                unavailableReason: workspace.chatSendUnavailableReason(from: paneID),
                stop: { XCTFail("Send must not stop another run") },
                continueResponse: { XCTFail("A storage failure must not continue the first prompt") },
                send: { workspace.sendChat(from: paneID) })
        }

        await storage.commitThenFailEvery(.beginExecution, with: .unavailable)
        await storage.holdNext(.terminalExecution)
        pane.draft = firstPrompt
        XCTAssertTrue(workspace.canSubmitChat(from: paneID),
            workspace.chatSendUnavailableReason(from: paneID) ?? "Expected the initial composer to be ready")
        guard pane.send() else { return XCTFail("Initial Send never entered the storage-error fixture") }
        // The producer awaits its terminal write before it can display the
        // failure or return. Deliberately hold that write in the test storage.
        try await eventually { await storage.isHeld() || pane.state == .failed }
        guard await storage.isHeld() else {
            let starts = await storage.attemptedIDs(for: .beginExecution)
            return XCTFail("Terminal fixture was not reached; observed \(starts.count) begin attempts")
        }

        pane.draft = queuedDraft
        let queuedRevision = pane.draftRevision
        XCTAssertTrue(pane.isRunning)
        XCTAssertFalse(workspace.canSubmitChat(from: paneID))
        XCTAssertEqual(workspace.chatSendUnavailableReason(from: paneID),
            "Wait for this turn to finish or press Stop.")
        workspace.sendFocusedChat()
        XCTAssertTrue(pane.draft.utf8.elementsEqual(queuedDraft.utf8))
        XCTAssertEqual(pane.draftRevision, queuedRevision)
        let heldRequests = await runtime.requestCount()
        XCTAssertEqual(heldRequests, 0)

        // The failure message follows .failed in the producer. Sample the
        // next admission invalidation synchronously, while the reservation
        // is still held and before the cleanup gate reopens.
        let beforeRelease = expectation(description: "Displayed failure with the original thread still reserved")
        withObservationTracking {
            _ = pane.errorMessage
        } onChange: {
            MainActor.assumeIsolated {
                withObservationTracking {
                    _ = library.canStartRun(threadID: thread.id)
                } onChange: {
                    MainActor.assumeIsolated {
                        XCTAssertEqual(pane.state, .failed)
                        XCTAssertNotNil(pane.errorMessage)
                        XCTAssertEqual(library.thread(id: thread.id)?.executions.first?.failureCode, .storageFailure)
                        XCTAssertFalse(library.canStartRun(threadID: thread.id))
                        XCTAssertFalse(pane.canSend)
                        pane.dismissError()
                        XCTAssertFalse(pane.send(), "Displaying the failure does not release the first producer’s reservation.")
                        XCTAssertEqual(pane.errorMessage, NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription)
                        XCTAssertTrue(pane.draft.utf8.elementsEqual(queuedDraft.utf8))
                        XCTAssertEqual(pane.draftRevision, queuedRevision)

                        // The prepared-runtime UI can accept an explicit queued
                        // Send. Editing that draft cancels the queued intention.
                        XCTAssertTrue(pane.canQueueSendAfterCleanup)
                        let button = primaryAction()
                        XCTAssertEqual(button.mode, .send)
                        XCTAssertTrue(button.isEnabled)
                        button.activate()
                        XCTAssertEqual(pane.queuedSendMessage,
                            "Queued — sending once this turn finishes cleanup. Edit the draft to cancel.")
                        XCTAssertFalse(workspace.canSubmitChat(from: paneID))
                        XCTAssertTrue(pane.draft.utf8.elementsEqual(queuedDraft.utf8))
                        XCTAssertEqual(pane.draftRevision, queuedRevision)
                        pane.draft = nextDraft
                        XCTAssertNotEqual(pane.draftRevision, queuedRevision)
                        beforeRelease.fulfill()
                    }
                }
            }
        }

        await storage.clearCommittedFailure()
        await storage.release()
        await fulfillment(of: [beforeRelease], timeout: 2)
        let document = try await storage.load(ownerID: owner)
        let durable = try XCTUnwrap(document.threads.first { $0.id == thread.id })
        XCTAssertEqual(durable.messages.map(\.role), [.user])
        XCTAssertEqual(durable.messages.map(\.content), [firstPrompt])
        XCTAssertEqual(durable.executions.map(\.status), [.error])
        XCTAssertEqual(durable.executions.first?.failureCode, .storageFailure)
        XCTAssertNil(durable.executions.first?.assistantMessageID)
        let starts = await storage.attemptedIDs(for: .beginExecution)
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(starts.first, starts.last)

        let joined = await library.drain(threadID: thread.id)
        XCTAssertTrue(joined)
        XCTAssertTrue(library.canStartRun(threadID: thread.id))
        XCTAssertTrue(pane.canSend)
        let nextRevision = pane.draftRevision
        try await eventually {
            workspace.canSubmitChat(from: paneID) &&
                pane.queuedSendMessage == "Queued Send canceled because its draft, chat, or access changed. Your draft is kept."
        }
        let requestsBeforeExplicitSend = await runtime.requestCount()
        XCTAssertEqual(requestsBeforeExplicitSend, 0)
        XCTAssertTrue(pane.draft.utf8.elementsEqual(nextDraft.utf8))
        XCTAssertEqual(pane.draftRevision, nextRevision)

        primaryAction().activate()
        let request = try await runtime.nextRequest()
        XCTAssertTrue(request.prompt.utf8.elementsEqual(
            nextDraft.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        pane.cancel()
        await pane.drain().value
        try await eventually { await library.drain(threadID: thread.id) }
        let finalRequests = await runtime.requestCount()
        XCTAssertEqual(finalRequests, 1)
    }

    func testFullRunOwnerRejectsLateEventsAfterThreadSwitch() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let first = try await library.createThread(), second = try await library.createThread()
        let runtime = NativeChatRuntimeStub(finishesOnCancel: false)
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: first.id); pane.draft = "Old thread"; XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        pane.select(threadID: second.id)
        XCTAssertEqual(pane.selectedThreadID, second.id)
        XCTAssertEqual(pane.state, .idle)
        XCTAssertTrue(pane.messages.isEmpty)

        await runtime.emit(.accepted, requestID: request.requestID)
        await runtime.emit(.delta("stale"), requestID: request.requestID)
        await runtime.emit(.completed(text: "stale result", finishReason: nil, usage: nil), requestID: request.requestID)
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(pane.selectedThreadID, second.id)
        XCTAssertTrue(pane.messages.isEmpty)
        XCTAssertEqual(pane.streamingResponse, "")
        XCTAssertEqual(library.thread(id: second.id)?.messages.count, 0)
        let cancelled = await runtime.cancelledIDs()
        XCTAssertEqual(cancelled, [request.requestID])
    }

    func testFullRunOwnerRejectsLateFailureAfterThreadSwitch() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let first = try await library.createThread(), second = try await library.createThread()
        let runtime = NativeChatRuntimeStub(finishesOnCancel: false)
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: first.id); pane.draft = "Old failure"; XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        pane.select(threadID: second.id)

        await runtime.fail(
            .runtimeFailure(code: "late-provider-error", message: "must remain hidden"),
            requestID: request.requestID
        )
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(pane.selectedThreadID, second.id)
        XCTAssertEqual(pane.state, .idle)
        XCTAssertNil(pane.errorMessage)
        XCTAssertTrue(pane.messages.isEmpty)
        XCTAssertEqual(library.thread(id: second.id)?.messages.count, 0)
    }

    func testOneActiveRunPerThreadButDifferentThreadsAndDraftsRemainIndependent() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let firstThread = try await library.createThread(), secondThread = try await library.createThread()
        let firstRuntime = NativeChatRuntimeStub(), secondRuntime = NativeChatRuntimeStub()
        let first = NativeChatPaneStore(
            paneID: UUID(), runtime: firstRuntime, provider: .developerDefault, library: library
        )
        let second = NativeChatPaneStore(
            paneID: UUID(), runtime: secondRuntime, provider: .developerDefault, library: library
        )
        first.select(threadID: firstThread.id); second.select(threadID: firstThread.id)
        first.draft = "first"; second.draft = "second"
        XCTAssertTrue(first.send())
        XCTAssertFalse(second.send())
        XCTAssertEqual(second.draft, "second")
        XCTAssertEqual(
            second.errorMessage,
            NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription
        )
        let firstRequest = try await firstRuntime.nextRequest()
        try await eventually { library.thread(id: firstThread.id)?.messages.count == 1 }

        second.dismissError(); second.select(threadID: secondThread.id)
        XCTAssertEqual(second.draft, "second")
        XCTAssertTrue(second.send())
        let secondRequest = try await secondRuntime.nextRequest()
        XCTAssertNotEqual(firstRequest.requestID, secondRequest.requestID)
        XCTAssertEqual(first.selectedThreadID, firstThread.id)
        XCTAssertEqual(second.selectedThreadID, secondThread.id)

        first.cancel(); second.cancel()
        await first.drain().value; await second.drain().value
        try await eventually { await library.drain() }
    }

    func testDeleteSynchronouslyInvalidatesAllAttachedPanesAndWaitsForCancellation() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let thread = try await library.createThread(), cancelGate = ChatPaneAsyncGate()
        let firstRuntime = NativeChatRuntimeStub(cancellationGate: cancelGate, finishesOnCancel: false)
        let first = NativeChatPaneStore(
            paneID: UUID(), runtime: firstRuntime, provider: .developerDefault, library: library
        )
        let second = NativeChatPaneStore(
            paneID: UUID(), runtime: NativeChatRuntimeStub(), provider: .developerDefault, library: library
        )
        first.select(threadID: thread.id); second.select(threadID: thread.id)
        first.draft = "Delete while active"; XCTAssertTrue(first.send())
        _ = try await firstRuntime.nextRequest()
        let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))
        let deleting = Task {
            try await library.delete(confirmation, runtimeCleanupWait: .seconds(2))
        }
        await cancelGate.waitUntilEntered()

        XCTAssertNil(first.selectedThreadID)
        XCTAssertNil(second.selectedThreadID)
        XCTAssertNotNil(library.thread(id: thread.id), "Deletion committed before provider cancellation drained")
        await cancelGate.release()
        try await deleting.value
        let cancelledIDs = await firstRuntime.cancelledIDs()
        let requestID = try XCTUnwrap(cancelledIDs.first)
        await firstRuntime.emit(.delta("late"), requestID: requestID)
        await firstRuntime.emit(.completed(text: "late result", finishReason: nil, usage: nil), requestID: requestID)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(library.thread(id: thread.id))
        XCTAssertTrue(first.messages.isEmpty); XCTAssertTrue(second.messages.isEmpty)
    }

    func testDeleteDrainsCompletionAdmittedBeforeFreezeThenDeletesItsExactProjection() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        pane.draft = "Delete after admitted completion"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))
        await storage.holdNext(.completeExecution)
        await runtime.emit(.completed(
            text: "Already admitted",
            finishReason: "stop",
            usage: try NativeRuntimeTokenUsage(totalTokens: 0)
        ), requestID: request.requestID)
        try await eventually { await storage.isHeld() }

        let deletion = Task {
            try await library.delete(confirmation, runtimeCleanupWait: .seconds(2))
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNotNil(library.thread(id: thread.id), "Delete crossed an admitted completion")
        await storage.release()

        try await deletion.value
        XCTAssertNil(library.thread(id: thread.id))
    }

    func testDeleteFreezeForcesPostFreezeProviderResultToCancelledTerminalBeforeRemoval() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub(finishesOnCancel: false)
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        pane.draft = "Delete wins"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))
        await storage.holdNext(.deleteThread)

        let deletion = Task {
            try await library.delete(confirmation, runtimeCleanupWait: .seconds(2))
        }
        try await eventually { pane.selectedThreadID == nil }
        await runtime.emit(.completed(
            text: "Too late",
            finishReason: "stop",
            usage: nil
        ), requestID: request.requestID)
        try await eventually {
            library.thread(id: thread.id)?.executions.first?.status == .cancelled
        }
        try await eventually { await storage.isHeld() }
        XCTAssertEqual(library.thread(id: thread.id)?.messages.map(\.content), ["Delete wins"])
        await storage.release()

        try await deletion.value
        XCTAssertNil(library.thread(id: thread.id))
    }

    func testDeleteAllowsExactRetainedTerminalRecoveryThatCommitsDuringDrain() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        pane.draft = "Recover before delete"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await storage.failEvery(.terminalExecution, with: .unavailable)
        await runtime.fail(
            .runtimeFailure(code: "provider-test", message: "provider failed"),
            requestID: request.requestID
        )
        try await eventually { pane.state == .failed }
        let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))

        await storage.clearPermanentFailure()
        try await library.delete(confirmation)

        XCTAssertNil(library.thread(id: thread.id))
        let deleteAttempts = await storage.attemptedIDs(for: .deleteThread)
        XCTAssertFalse(deleteAttempts.isEmpty)
    }

    func testDeleteFailsClosedWhileExactRetainedTerminalCannotPersist() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        pane.draft = "Do not delete an unresolved terminal"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await storage.failEvery(.terminalExecution, with: .unavailable)
        await runtime.fail(
            .runtimeFailure(code: "provider-test", message: "provider failed"),
            requestID: request.requestID
        )
        try await eventually { pane.state == .failed }
        let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))

        do {
            try await library.delete(confirmation)
            XCTFail("Delete succeeded without the admitted terminal transition becoming durable")
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryServiceError, .terminalPersistenceFailed)
        }
        let preserved = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(preserved.executions.map(\.status), [.running])
        XCTAssertEqual(preserved.messages.map(\.role), [.user])
        let deleteAttempts = await storage.attemptedIDs(for: .deleteThread)
        XCTAssertTrue(deleteAttempts.isEmpty)
    }

    func testDeleteUsesCanonicalMaxWhenAssistantTimestampAdvancesPastCompletionTimestamp() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let clock = ChatPaneAdvancingClock(Date(timeIntervalSince1970: 2_000_000_000))
        let library = NativeChatLibraryService(
            ownerID: owner,
            profile: profile,
            storage: storage,
            now: { clock.next() }
        )
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        pane.draft = "Assistant time advances"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))
        await storage.holdNext(.completeExecution)
        await runtime.emit(
            .completed(text: "Later assistant timestamp", finishReason: "stop", usage: nil),
            requestID: request.requestID
        )
        try await eventually { await storage.isHeld() }

        let deleting = Task {
            try await library.delete(confirmation, runtimeCleanupWait: .seconds(2))
        }
        await storage.release()
        try await deleting.value

        XCTAssertNil(library.thread(id: thread.id))
    }

    func testUnavailableFailedStartReadbackMakesDeleteFailClosedThenExactAbsenceRecovers() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        await storage.failNext(.beginExecution, with: .documentTooLarge)
        await storage.failNextLoad(with: .unavailable)
        pane.draft = "Unknown failed start"
        XCTAssertTrue(pane.send())
        try await eventually { pane.state == .failed }
        let unresolvedDrain = await library.drain(threadID: thread.id)
        XCTAssertFalse(unresolvedDrain, "Drain reported success while the failed-start owner remained unresolved")
        let firstConfirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))

        await storage.failNextLoad(with: .unavailable)
        do {
            try await library.delete(firstConfirmation)
            XCTFail("Delete succeeded while the captured execution-start readback was unavailable")
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryServiceError, .terminalPersistenceFailed)
        }
        XCTAssertNotNil(library.thread(id: thread.id))
        let firstDeleteAttempts = await storage.attemptedIDs(for: .deleteThread)
        XCTAssertTrue(firstDeleteAttempts.isEmpty)
        let blockedPane = NativeChatPaneStore(
            paneID: UUID(), runtime: NativeChatRuntimeStub(), provider: .developerDefault, library: library
        )
        blockedPane.select(threadID: thread.id)
        blockedPane.draft = "Still owned"
        XCTAssertFalse(blockedPane.send())
        XCTAssertEqual(blockedPane.errorMessage, NativeChatLibraryServiceError.threadBusy.localizedDescription)

        let recoveredConfirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))
        try await library.delete(recoveredConfirmation)
        XCTAssertNil(library.thread(id: thread.id))
        let successfulDeleteAttempts = await storage.attemptedIDs(for: .deleteThread)
        XCTAssertEqual(successfulDeleteAttempts.count, 1)
        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let drained = await preparation.drain()
        XCTAssertTrue(drained, "Successful delete left a captured failed-start owner orphaned")
    }

    func testDeleteRecoversAmbiguouslyCommittedStartWithExactCancellationAndNoOrphan() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        await storage.commitThenFailEvery(.beginExecution, with: .unavailable)
        await storage.failNextLoad(with: .unavailable)
        pane.draft = "Committed start with unknown readback"
        XCTAssertTrue(pane.send())
        try await eventually { pane.state == .failed }
        await storage.clearCommittedFailure()
        let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))

        try await library.delete(confirmation)

        XCTAssertNil(library.thread(id: thread.id))
        let terminalAttempts = await storage.attemptedIDs(for: .terminalExecution)
        XCTAssertEqual(terminalAttempts.count, 1)
        let deleteAttempts = await storage.attemptedIDs(for: .deleteThread)
        XCTAssertEqual(deleteAttempts.count, 1)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)
        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let drained = await preparation.drain()
        XCTAssertTrue(drained, "Successful delete retained the recovered start owner")
    }

    func testDeleteRejectsUnrelatedThreadMutationThatWinsDuringItsDrain() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let gate = ChatPaneAsyncGate()
        let runtime = NativeChatRuntimeStub(cancellationGate: gate, finishesOnCancel: false)
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        let thread = try await library.createThread()
        pane.select(threadID: thread.id)
        pane.draft = "Race delete"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))
        let deletion = Task { try await library.delete(confirmation) }
        await gate.waitUntilEntered()

        let beforeRename = try XCTUnwrap(library.thread(id: thread.id))
        _ = try await storage.mutate(
            ownerID: owner,
            mutationID: NativeChatMutationID(sequence: 10_000),
            mutation: .rename(
                threadID: thread.id,
                expectedThreadRevision: beforeRename.revision,
                title: "Unrelated winner",
                updatedAt: Date(),
                expectedGeneration: library.generation
            )
        )
        await runtime.emit(.completed(text: "Late", finishReason: nil, usage: nil), requestID: request.requestID)
        await gate.release()

        do {
            try await deletion.value
            XCTFail("Delete accepted an unrelated title mutation")
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryServiceError, .staleConfirmation)
        }
        let readBack = try await storage.load(ownerID: owner)
        XCTAssertEqual(readBack.threads.first?.title, "Unrelated winner")
    }

    func testDeleteWaitsForCancellationAlreadyDetachedByThreadSwitch() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let firstThread = try await library.createThread(), secondThread = try await library.createThread()
        let cancellationGate = ChatPaneAsyncGate()
        let runtime = NativeChatRuntimeStub(cancellationGate: cancellationGate, finishesOnCancel: false)
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: firstThread.id)
        pane.draft = "Switch while cancellation drains"
        XCTAssertTrue(pane.send())
        _ = try await runtime.nextRequest()

        pane.select(threadID: secondThread.id)
        await cancellationGate.waitUntilEntered()
        let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: firstThread.id))
        let deleting = Task {
            try await library.delete(confirmation, runtimeCleanupWait: .seconds(2))
        }
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertNotNil(
            library.thread(id: firstThread.id),
            "Deletion committed while an earlier provider cancellation still owned the thread"
        )
        await cancellationGate.release()
        try await deleting.value
        XCTAssertNil(library.thread(id: firstThread.id))
        XCTAssertEqual(pane.selectedThreadID, secondThread.id)
        XCTAssertEqual(pane.state, .idle)
    }

    func testQuitDuringUserCommitJoinsTheCommitWithoutStartingRuntime() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        await storage.holdNext(.beginExecution)
        pane.draft = "Commit during quit"; XCTAssertTrue(pane.send())
        try await eventually { await storage.isHeld() }
        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let draining = Task { await preparation.drain() }
        try await Task.sleep(for: .milliseconds(20))
        let countBeforeRelease = await runtime.requestCount()
        XCTAssertEqual(countBeforeRelease, 0)

        await storage.release()
        if !(await draining.value) {
            try await eventually { await preparation.drain() }
        }
        XCTAssertEqual(library.thread(id: thread.id)?.messages.map(\.content), ["Commit during quit"])
        let countAfterDrain = await runtime.requestCount()
        XCTAssertEqual(countAfterDrain, 0, "Quit started a provider after joining the user commit")
        preparation.cancel()
        try await eventually { library.state == .ready }
    }

    func testQuitFreezesAdmissionAndJoinsAssistantCommit() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id); pane.draft = "Before quit"; XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await storage.holdNext(.completeExecution)
        await runtime.emit(.completed(text: "Joined completion", finishReason: nil, usage: nil), requestID: request.requestID)
        try await eventually { await storage.isHeld() }
        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        XCTAssertFalse(pane.canSend)
        var finished = false
        let draining = Task {
            let result = await preparation.drain()
            finished = true
            return result
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(finished)
        await storage.release()
        if !(await draining.value) {
            try await eventually { await preparation.drain() }
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(library.thread(id: thread.id)?.messages.map(\.content), ["Before quit", "Joined completion"])
        preparation.cancel()
        try await eventually { library.state == .ready }
    }

    func testCancelledQuitLeavesAnActivePaneIdleReusableAndRejectsLateOutput() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub(finishesOnCancel: false)
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        pane.draft = "Interrupted by quit"
        XCTAssertTrue(pane.send())
        let oldRequest = try await runtime.nextRequest()

        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        XCTAssertEqual(pane.state, .idle)
        XCTAssertEqual(pane.streamingResponse, "")
        preparation.cancel()
        await pane.drain().value
        try await eventually { library.state == .ready }
        let interruptedExecution = try XCTUnwrap(library.thread(id: thread.id)?.executions.first)
        XCTAssertEqual(interruptedExecution.status, .interrupted)
        XCTAssertEqual(interruptedExecution.failureCode, .appRestart)
        XCTAssertNil(interruptedExecution.assistantMessageID)

        await runtime.emit(.delta("stale"), requestID: oldRequest.requestID)
        await runtime.emit(.completed(text: "stale", finishReason: nil, usage: nil), requestID: oldRequest.requestID)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(library.state, .ready)
        XCTAssertEqual(pane.state, .idle)
        XCTAssertEqual(pane.streamingResponse, "")
        XCTAssertFalse(pane.messages.contains(where: { $0.content == "stale" }))

        pane.draft = "Usable after cancel"
        XCTAssertTrue(pane.send())
        _ = try await runtime.nextRequest(after: oldRequest.requestID)
    }

    func testCancelWhileUserCommitIsHeldNeverStartsRuntimeOrLeavesPaneRunning() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), cancelGate = ChatPaneAsyncGate()
        let runtime = NativeChatRuntimeStub(cancellationGate: cancelGate, finishesOnCancel: false)
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        await storage.holdNext(.beginExecution)
        pane.draft = "Cancel while saving"
        XCTAssertTrue(pane.send())
        try await eventually { await storage.isHeld() }

        pane.cancel()
        await cancelGate.waitUntilEntered()
        await storage.release()
        try await Task.sleep(for: .milliseconds(30))
        let requestCountBeforeCancelFinishes = await runtime.requestCount()
        XCTAssertEqual(requestCountBeforeCancelFinishes, 0)
        if case .running = pane.state { XCTFail("Cancelled preparation became running") }

        await cancelGate.release()
        await pane.drain().value
        XCTAssertEqual(pane.state, .idle)
        XCTAssertEqual(pane.streamingResponse, "")
        let finalRequestCount = await runtime.requestCount()
        XCTAssertEqual(finalRequestCount, 0, "Cancelled durable preparation reached the provider")
        XCTAssertEqual(library.thread(id: thread.id)?.messages.map(\.content), ["Cancel while saving"])
    }

    func testStopDuringUncommittedBeginExecutionRestoresPromptAfterRelease() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        await storage.holdNext(.beginExecution, thenFailWith: .documentTooLarge)
        let raw = " \nKeep this unsent prompt e\u{301}\n "
        pane.draft = raw
        let revision = pane.draftRevision
        XCTAssertTrue(pane.send())
        try await eventually { await storage.isHeld() }
        XCTAssertEqual(Array(pane.draft.utf8), Array(raw.utf8))
        XCTAssertEqual(pane.draftRevision, revision)
        XCTAssertFalse(pane.canSend)
        let beforeAckRequests = await runtime.requestCount()
        XCTAssertEqual(beforeAckRequests, 0)

        pane.cancel()
        await storage.release()
        await pane.drain().value
        try await eventually { pane.state == .idle }
        guard pane.draft.utf8.elementsEqual(raw.utf8) else {
            return XCTFail("Stop lost a prompt whose user message never committed: \(pane.draft.debugDescription)")
        }
        XCTAssertNil(pane.errorMessage)
        XCTAssertEqual(library.thread(id: thread.id)?.messages.isEmpty, true)
        XCTAssertEqual(library.thread(id: thread.id)?.executions.isEmpty, true)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)
        XCTAssertTrue(pane.send(), "A proven-absent begin releases its reservation for the restored prompt")
        _ = try await runtime.nextRequest()
        pane.cancel()
        await pane.drain().value
    }

    func testStopDuringUncommittedBeginExecutionNeverOverwritesNewDraft() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        await storage.holdNext(.beginExecution, thenFailWith: .documentTooLarge)
        pane.draft = "Original prompt"
        XCTAssertTrue(pane.send())
        try await eventually { await storage.isHeld() }

        pane.cancel()
        pane.draft = "Typed after Stop"
        await storage.release()
        await pane.drain().value
        try await eventually { pane.state == .idle }
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(pane.draft, "Typed after Stop")
        XCTAssertEqual(library.thread(id: thread.id)?.messages.isEmpty, true)
    }

    func testStopAfterBeginExecutionCommitsNeverRestoresCommittedPrompt() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        await storage.holdNext(.beginExecution)
        pane.draft = "Committed before Stop settled"
        XCTAssertTrue(pane.send())
        try await eventually { await storage.isHeld() }

        pane.cancel()
        await storage.release()
        await pane.drain().value
        try await eventually { pane.state == .idle }
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(pane.draft, "")
        let durable = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(durable.messages.map(\.content), ["Committed before Stop settled"])
        XCTAssertEqual(durable.executions.map(\.status), [.cancelled])
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)
    }

    func testStopWithUncertainBeginReadbackRetainsInertRawPromptWhileReservationIsRetained() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        await storage.holdNext(.beginExecution, thenFailWith: .documentTooLarge)
        let raw = " \nPossibly committed e\u{301}\n "
        pane.draft = raw
        let revision = pane.draftRevision
        XCTAssertTrue(pane.send())
        try await eventually { await storage.isHeld() }

        pane.cancel()
        await storage.failNextLoad(with: .unavailable)
        await storage.release()
        await pane.drain().value
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(Array(pane.draft.utf8), Array(raw.utf8), "Unknown commitment must not destroy raw input")
        XCTAssertEqual(pane.draftRevision, revision)
        XCTAssertFalse(pane.canSend, "Retained text grants no replay or bypass of the unresolved reservation")
        let requests = await runtime.requestCount()
        XCTAssertEqual(requests, 0)
        XCTAssertFalse(library.canStartRun(threadID: thread.id), "The uncertain start must keep its reservation")
    }

    func testStopThenThreadSwitchNeverRestoresPromptIntoAnotherThread() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread(), other = try await library.createThread()
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: thread.id)
        await storage.holdNext(.beginExecution, thenFailWith: .documentTooLarge)
        pane.draft = "Belongs to the first thread"
        XCTAssertTrue(pane.send())
        try await eventually { await storage.isHeld() }

        pane.cancel()
        pane.select(threadID: other.id)
        await storage.release()
        await pane.drain().value
        try await eventually { await library.drain(threadID: thread.id) }
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(pane.selectedThreadID, other.id)
        XCTAssertEqual(pane.draft, "")
        XCTAssertEqual(library.thread(id: thread.id)?.messages.isEmpty, true)
    }

    func testRetryAnsweredTurnCommitsBranchBeforeLaunchingExactPromptAndPersistsAnswer() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: storage
        )
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Question"), (.assistant, "Old answer")])
        let sourceBefore = try XCTUnwrap(library.thread(id: source.id))
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)

        let confirmation = try XCTUnwrap(pane.makeRetryConfirmation())
        XCTAssertTrue(pane.confirmBranch(confirmation))
        XCTAssertFalse(pane.confirmBranch(confirmation), "A consumed confirmation issued a second branch")
        let request = try await runtime.nextRequest()

        XCTAssertEqual(request.prompt, "Question")
        XCTAssertEqual(request.history, [])
        let branchID = try XCTUnwrap(pane.selectedThreadID)
        XCTAssertNotEqual(branchID, source.id)
        XCTAssertEqual(library.thread(id: branchID)?.messages.map(\.content), ["Question"])
        XCTAssertEqual(library.thread(id: branchID)?.executions.map(\.executionID), [request.requestID])
        XCTAssertEqual(library.thread(id: branchID)?.executions.map(\.status), [.running])
        XCTAssertEqual(library.thread(id: branchID)?.lineage?.parentThreadID, source.id)
        XCTAssertEqual(library.thread(id: source.id), sourceBefore)

        await storage.holdNext(.completeExecution)
        await runtime.emit(.completed(text: "New durable answer", finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { await storage.isHeld() }
        XCTAssertEqual(pane.messages.map(\.content), ["Question"])
        XCTAssertEqual(library.thread(id: branchID)?.messages.map(\.content), ["Question"])
        await storage.release()
        try await eventually { pane.state == .idle }
        XCTAssertEqual(library.thread(id: branchID)?.messages.map(\.content), ["Question", "New durable answer"])
        XCTAssertEqual(library.thread(id: branchID)?.executions.map(\.status), [.complete])
        XCTAssertEqual(pane.messages.map(\.content), ["Question", "New durable answer"])
    }

    func testRetryTrimsLegacyPromptIdenticallyForStorageAndProvider() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let source = try legacyPaneThread(content: "  Legacy prompt \n")
        let storage = NativeChatThreadMemoryStorage(
            document: try NativeChatLibraryDocument(ownerID: owner, threads: [source])
        )
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)

        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        try await eventually {
            if case .branching = pane.state { return false }
            return true
        }
        XCTAssertNil(pane.errorMessage)
        let request = try await runtime.nextRequest()
        let branch = try XCTUnwrap(pane.selectedThreadID.flatMap { library.thread(id: $0) })

        XCTAssertEqual(request.prompt, "Legacy prompt")
        XCTAssertEqual(branch.messages.map(\.content), ["Legacy prompt"])
        XCTAssertEqual(branch.messages.last?.content, request.prompt)
        XCTAssertEqual(library.thread(id: source.id), source)
        pane.cancel()
        await pane.drain().value
    }

    func testWhitespaceOnlyLegacyRetryFailsBeforeMintCommitOrProviderLaunch() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let source = try legacyPaneThread(content: " \n\t ")
        let storage = NativeChatThreadMemoryStorage(
            document: try NativeChatLibraryDocument(ownerID: owner, threads: [source])
        )
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)

        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        try await eventually { pane.state == .failed }

        XCTAssertEqual(pane.errorMessage, "The chat message is empty or exceeds its supported size limit.")
        XCTAssertEqual(library.threads, [source])
        let mintCount = await profile.mintCount()
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(mintCount, 0, "Invalid legacy content reached mutation-ID minting")
        XCTAssertEqual(requestCount, 0, "Invalid legacy content reached the provider")
    }

    func testMiddleEditUsesOnlyCommittedPrefixAsBoundedProviderHistory() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let source = try await seedThread(library, messages: [
            (.user, "First question"), (.assistant, "First answer"),
            (.user, "Original follow-up"), (.assistant, "Old follow-up answer"),
        ])
        let sourceBefore = try XCTUnwrap(library.thread(id: source.id))
        let targetID = try XCTUnwrap(source.messages.first { $0.content == "Original follow-up" }?.id)
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)

        let confirmation = try XCTUnwrap(pane.makeEditConfirmation(messageID: targetID))
        XCTAssertTrue(pane.confirmBranch(confirmation, editedPrompt: "  Better follow-up  "))
        let request = try await runtime.nextRequest()

        XCTAssertEqual(request.prompt, "Better follow-up")
        XCTAssertEqual(request.history, [
            .init(role: .user, content: "First question"),
            .init(role: .assistant, content: "First answer"),
        ])
        let branch = try XCTUnwrap(pane.selectedThreadID.flatMap { library.thread(id: $0) })
        XCTAssertEqual(branch.messages.map(\.content), ["First question", "First answer", "Better follow-up"])
        XCTAssertEqual(branch.title, NativeChatThreadRecord.derivedTitle(from: "Better follow-up"))
        XCTAssertEqual(branch.executions.map(\.executionID), [request.requestID])
        XCTAssertEqual(branch.executions.map(\.status), [.running])
        XCTAssertEqual(library.thread(id: source.id), sourceBefore)
    }

    func testBranchStorageFailureKeepsSourceSelectedAndNeverLaunchesProvider() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Retry me")])
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)
        await storage.failNext(.branchThread, with: .documentTooLarge)

        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        try await eventually { pane.state == .failed }

        XCTAssertEqual(pane.selectedThreadID, source.id)
        XCTAssertEqual(pane.errorMessage, "The local chat library reached its 4 MiB storage limit.")
        XCTAssertEqual(library.threads.count, 1)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)
    }

    func testDefiniteBranchStartFailureReleasesReservationForLaterSameThreadBranchAndQuit() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Retry after start failure")])
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)
        await storage.failNext(.startExecution, with: .documentTooLarge)

        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        try await eventually { pane.state == .failed }
        XCTAssertEqual(pane.errorMessage, NativeChatLibraryError.documentTooLarge.localizedDescription)
        let failedBranchID = try XCTUnwrap(pane.selectedThreadID)
        XCTAssertTrue(library.thread(id: failedBranchID)?.executions.isEmpty == true)
        let requestCountAfterFailure = await runtime.requestCount()
        XCTAssertEqual(requestCountAfterFailure, 0)

        pane.dismissError()
        XCTAssertTrue(
            pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())),
            "A definitely absent branch start must release its same-thread reservation"
        )
        _ = try await runtime.nextRequest()
        let successfulBranchID = try XCTUnwrap(pane.selectedThreadID)
        pane.cancel()
        await pane.drain().value
        try await eventually { await library.drain(threadID: successfulBranchID) }
        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let drained = await preparation.drain()
        XCTAssertTrue(drained)
    }

    func testStopDuringFailedBranchStartWithUnavailableReadbackStaysIdleAndFailClosed() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Stop unresolved branch")])
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)
        await storage.holdNext(.startExecution)
        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        try await eventually { await storage.isHeld() }
        let branchID = try XCTUnwrap(pane.selectedThreadID)
        guard case .preparing(let requestID) = pane.state else {
            return XCTFail("Branch did not retain its preparing owner while start storage was held")
        }

        pane.cancel()
        XCTAssertEqual(pane.state, .cancelling(requestID: requestID))
        await storage.failEvery(.startExecution, with: .documentTooLarge)
        await storage.failNextLoad(with: .unavailable)
        let stopping = pane.drain()
        await storage.release()
        await stopping.value

        XCTAssertEqual(pane.state, .idle)
        XCTAssertNil(pane.errorMessage)
        let durableBranch = try XCTUnwrap(library.thread(id: branchID))
        XCTAssertEqual(durableBranch.messages.map(\.role), [.user])
        XCTAssertTrue(durableBranch.executions.isEmpty, "An unresolved failed start produced a false terminal")
        let providerRequestCount = await runtime.requestCount()
        XCTAssertEqual(providerRequestCount, 0)

        try await eventually {
            library.runtimeCleanupState(threadID: branchID) == .settled
        }
        let secondPane = NativeChatPaneStore(
            paneID: UUID(), runtime: NativeChatRuntimeStub(), provider: .developerDefault, library: library
        )
        secondPane.select(threadID: branchID)
        secondPane.draft = "Must remain blocked"
        XCTAssertFalse(secondPane.send())
        XCTAssertEqual(secondPane.errorMessage, NativeChatLibraryServiceError.threadBusy.localizedDescription)
        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let drained = await preparation.drain()
        XCTAssertFalse(drained)
    }

    func testSwitchDuringHeldBranchCommitLeavesBranchDiscoverableWithoutHijackingOrLateError() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Branch in flight")])
        let newerSelection = try await library.createThread()
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)
        await storage.holdNext(.branchThread)
        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        try await eventually { await storage.isHeld() }

        pane.select(threadID: newerSelection.id)
        XCTAssertEqual(pane.selectedThreadID, newerSelection.id)
        await storage.release()
        await pane.drain().value
        try await eventually { library.threads.count == 3 }

        XCTAssertEqual(pane.selectedThreadID, newerSelection.id)
        XCTAssertEqual(pane.state, .idle)
        XCTAssertNil(pane.errorMessage)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)
        XCTAssertTrue(library.threads.contains { $0.lineage?.parentThreadID == source.id })
    }

    func testSwitchAfterBranchCommitButBeforeStartReadbackCancelsExecutionWithoutProviderLaunch() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Branch before start")])
        let other = try await library.createThread()
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)
        await storage.holdNext(.startExecution)
        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        try await eventually { await storage.isHeld() }
        let branchID = try XCTUnwrap(pane.selectedThreadID)

        pane.select(threadID: other.id)
        await storage.release()
        await pane.drain().value

        XCTAssertEqual(pane.selectedThreadID, other.id)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)
        let branch = try XCTUnwrap(library.thread(id: branchID))
        XCTAssertEqual(branch.executions.map(\.status), [.cancelled])
        XCTAssertEqual(branch.messages.map(\.role), [.user])
    }

    func testQuitInvalidatesHeldBranchAndDrainWaitsForItsStorageTransaction() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Branch before quit")])
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)
        await storage.holdNext(.branchThread)
        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        try await eventually { await storage.isHeld() }

        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        var finished = false
        let draining = Task {
            let result = await preparation.drain()
            finished = true
            return result
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(finished)
        XCTAssertEqual(pane.state, .idle)

        await storage.release()
        let didDrain = await draining.value
        let requestCount = await runtime.requestCount()
        XCTAssertTrue(didDrain)
        XCTAssertEqual(requestCount, 0)
        XCTAssertNil(pane.errorMessage)
        XCTAssertTrue(library.threads.contains { $0.lineage?.parentThreadID == source.id })
    }

    func testCancelledQuitDoesNotThawAcrossBranchStartBeforeOwnedProviderTaskGap() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Branch start gap")])
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)
        await storage.holdNext(.startExecution)
        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        try await eventually { await storage.isHeld() }
        let branchID = try XCTUnwrap(pane.selectedThreadID)

        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        preparation.cancel()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(
            library.state,
            .shuttingDown,
            "Cancelled Quit thawed while the branch owned a durable-start admission"
        )
        let requestCountBeforeRelease = await runtime.requestCount()
        XCTAssertEqual(requestCountBeforeRelease, 0)

        await storage.release()
        try await eventually { library.state == .ready }
        await pane.drain().value
        let branch = try XCTUnwrap(library.thread(id: branchID))
        XCTAssertEqual(branch.executions.map(\.status), [.cancelled])
        XCTAssertEqual(branch.messages.map(\.role), [.user])
        XCTAssertNil(branch.executions.first?.assistantMessageID)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)
    }

    func testBoundedHistoryLimitsAndLegacyBranchRefusesRequiredAutomaticMemory() async throws {
        let countOwner = LocalProfileID(), countProfile = ChatPaneProfile(countOwner)
        let countLimit = NativeRuntimeProtocolV1.maximumHistoryMessages
        let countPrefix = (0...countLimit).map { index in
            (index.isMultiple(of: 2) ? NativeChatMessageRole.user : .assistant, "count-\(index)")
        }
        let boundedCountHistory = countPrefix.map {
            NativeChatHistoryMessage(role: $0.0 == .user ? .user : .assistant, content: $0.1)
        }
        let boundedCount = NativeChatPaneStore.boundedHistory(boundedCountHistory, prompt: "retry")
        XCTAssertEqual(boundedCount.count, NativeRuntimeProtocolV1.maximumHistoryMessages)
        XCTAssertEqual(boundedCount.first?.content, "count-1")
        XCTAssertEqual(boundedCount.last?.content, "count-\(countLimit)")

        let countNow = Date(timeIntervalSince1970: 2_000_000_000)
        let countRecords = try (countPrefix + [(.user, "retry")]).enumerated().map {
            try NativeChatMessageRecord(
                role: $0.element.0,
                content: $0.element.1,
                createdAt: countNow.addingTimeInterval(Double($0.offset))
            )
        }
        let countSource = try NativeChatThreadRecord(
            createdAt: countNow,
            updatedAt: countNow.addingTimeInterval(Double(countRecords.count)),
            messages: countRecords
        )
        let countStorage = NativeChatThreadMemoryStorage(
            document: try NativeChatLibraryDocument(ownerID: countOwner, threads: [countSource])
        )
        let countLibrary = NativeChatLibraryService(
            ownerID: countOwner, profile: countProfile, storage: countStorage
        )
        await countLibrary.load()
        let countRuntime = NativeChatRuntimeStub()
        let countPane = NativeChatPaneStore(
            paneID: UUID(), runtime: countRuntime, provider: .developerDefault, library: countLibrary
        )
        countPane.select(threadID: countSource.id)
        XCTAssertTrue(countPane.confirmBranch(try XCTUnwrap(countPane.makeRetryConfirmation())))
        try await eventually { countPane.state == .failed }
        let countBranchID = try XCTUnwrap(countPane.selectedThreadID)
        XCTAssertNotEqual(countBranchID, countSource.id)
        XCTAssertEqual(countPane.errorMessage, NativeChatLibraryServiceError.notReady.localizedDescription,
                       "legacy storage cannot issue the source authority needed to prepare memory")
        let countBranch = try XCTUnwrap(countLibrary.thread(id: countBranchID))
        XCTAssertTrue(countBranch.executions.isEmpty)
        XCTAssertEqual(countBranch.messages.filter { $0.role == .user && $0.content == "retry" }.count, 1)
        let countRequests = await countRuntime.requestCount()
        XCTAssertEqual(countRequests, 0,
                       "legacy storage cannot bypass required authorized memory generation")

        for extraCharacter in [false, true] {
            let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
            let contents = [String(repeating: "a", count: extraCharacter ? 16_384 : 16_383)] +
                (0..<3).map { _ in String(repeating: "b", count: 16_384) }
            let history: [NativeChatHistoryMessage] = contents.enumerated().map {
                .init(role: $0.offset.isMultiple(of: 2) ? .user : .assistant, content: $0.element)
            }
            let bounded = NativeChatPaneStore.boundedHistory(history, prompt: "p")
            XCTAssertEqual(bounded.count, extraCharacter ? 3 : 4)
            XCTAssertLessThanOrEqual(1 + bounded.reduce(0) { $0 + $1.content.utf16.count },
                NativeRuntimeProtocolV2.maximumConversationCharacters)
            let now = Date(timeIntervalSince1970: 2_000_000_000)
            let records = try (history + [.init(role: .user, content: "p")]).enumerated().map {
                try NativeChatMessageRecord(role: $0.element.role == .user ? .user : .assistant,
                    content: $0.element.content, createdAt: now.addingTimeInterval(Double($0.offset)))
            }
            // Historical storage may contain larger text than a future wire request.
            // Seed it directly rather than asking an impossible stub request to run.
            let source = try NativeChatThreadRecord(createdAt: now, updatedAt: now.addingTimeInterval(4), messages: records)
            let storage = NativeChatThreadMemoryStorage(document: try NativeChatLibraryDocument(ownerID: owner, threads: [source]))
            let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
            await library.load()
            let runtime = NativeChatRuntimeStub()
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library)
            pane.select(threadID: source.id)
            XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
            try await eventually { pane.state == .failed }
            XCTAssertTrue(try XCTUnwrap(library.thread(id: try XCTUnwrap(pane.selectedThreadID))).executions.isEmpty)
            let requests = await runtime.requestCount(); XCTAssertEqual(requests, 0)
            await pane.drain().value
        }
        await countPane.drain().value
    }

    func testProviderFailureKeepsDurableBranchUserDiscoverableAfterLibraryRelaunch() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let storage = NativeChatThreadMemoryStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Try again")])
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)
        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        let request = try await runtime.nextRequest()
        let branchID = try XCTUnwrap(pane.selectedThreadID)
        await runtime.fail(
            .runtimeFailure(code: "provider-down", message: "Provider unavailable"),
            requestID: request.requestID
        )
        try await eventually { pane.state == .failed }
        XCTAssertEqual(pane.errorMessage, "Fusion stopped this turn because the model request failed.")
        XCTAssertEqual(library.thread(id: branchID)?.messages.map(\.content), ["Try again"])

        let relaunched = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await relaunched.load()
        XCTAssertEqual(relaunched.thread(id: branchID)?.messages.map(\.content), ["Try again"])
        XCTAssertEqual(relaunched.thread(id: branchID)?.lineage?.parentThreadID, source.id)

        let retryRuntime = NativeChatRuntimeStub()
        let retryPane = NativeChatPaneStore(
            paneID: UUID(), runtime: retryRuntime, provider: .developerDefault, library: relaunched
        )
        retryPane.select(threadID: branchID)
        XCTAssertTrue(retryPane.confirmBranch(try XCTUnwrap(retryPane.makeRetryConfirmation())))
        let retryRequest = try await retryRuntime.nextRequest()
        let secondBranchID = try XCTUnwrap(retryPane.selectedThreadID)
        XCTAssertNotEqual(secondBranchID, branchID)
        XCTAssertNotEqual(secondBranchID, source.id)
        XCTAssertEqual(retryRequest.prompt, "Try again")
        XCTAssertNil(retryRequest.maximumTurnOutputTokens)
        XCTAssertEqual(relaunched.thread(id: secondBranchID)?.lineage?.parentThreadID, branchID)
        retryPane.cancel(); await retryPane.drain().value
    }

    func testBranchedAssistantStorageFailureNeverPresentsUndurableCompletion() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Question")])
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)
        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        let request = try await runtime.nextRequest()
        let branchID = try XCTUnwrap(pane.selectedThreadID)
        await storage.failNext(.completeExecution, with: .documentTooLarge)

        await runtime.emit(.completed(text: "Never durable", finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { pane.state == .failed }

        XCTAssertEqual(pane.errorMessage, "The local chat library reached its 4 MiB storage limit.")
        XCTAssertEqual(pane.messages.map(\.content), ["Question"])
        XCTAssertEqual(library.thread(id: branchID)?.messages.map(\.content), ["Question"])
        XCTAssertFalse(pane.messages.contains { $0.content == "Never durable" })
    }

    func testEvolvedCompactedReplayNeverSelectsOrLaunchesBranchAgain() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let storage = EvolvedUncertainBranchStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Ambiguous retry")])
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)

        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        try await eventually { pane.state == .failed }

        XCTAssertEqual(pane.selectedThreadID, source.id)
        XCTAssertEqual(
            pane.errorMessage,
            "That branch already continued, so Fusion did not send the prompt again. Open it from Recent Chats."
        )
        let attempts = await storage.branchAttempts()
        XCTAssertEqual(attempts, 2)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)
        let evolved = try XCTUnwrap(library.threads.first { $0.lineage?.parentThreadID == source.id })
        XCTAssertEqual(evolved.messages.map(\.content), ["Ambiguous retry", "Already durable"])
        XCTAssertEqual(evolved.revision, 2)
    }

    func testTwoPanesCanCommitIndependentBranchesFromSameStableSource() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = BranchBarrierChatStorage(count: 2)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Shared source")])
        let firstRuntime = NativeChatRuntimeStub(), secondRuntime = NativeChatRuntimeStub()
        let first = NativeChatPaneStore(
            paneID: UUID(), runtime: firstRuntime, provider: .developerDefault, library: library
        )
        let second = NativeChatPaneStore(
            paneID: UUID(), runtime: secondRuntime, provider: .developerDefault, library: library
        )
        first.select(threadID: source.id); second.select(threadID: source.id)

        let firstConfirmation = try XCTUnwrap(first.makeRetryConfirmation())
        XCTAssertFalse(second.confirmBranch(firstConfirmation), "A confirmation escaped its originating pane")
        XCTAssertTrue(first.confirmBranch(firstConfirmation))
        XCTAssertTrue(second.confirmBranch(try XCTUnwrap(second.makeRetryConfirmation())))
        let firstRequest = try await firstRuntime.nextRequest()
        let secondRequest = try await secondRuntime.nextRequest()

        XCTAssertEqual(firstRequest.prompt, "Shared source")
        XCTAssertEqual(secondRequest.prompt, "Shared source")
        XCTAssertNotEqual(first.selectedThreadID, second.selectedThreadID)
        XCTAssertEqual(library.threads.filter { $0.lineage?.parentThreadID == source.id }.count, 2)
        first.cancel(); second.cancel()
        await first.drain().value; await second.drain().value
    }

    func testInvalidatedPendingBranchMintKeepsSourceRunExcludedUntilOperationFinishes() async throws {
        let owner = LocalProfileID(), profile = MintBarrierChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Stable source")])
        let branchRuntime = NativeChatRuntimeStub(), sourceRuntime = NativeChatRuntimeStub()
        let branchPane = NativeChatPaneStore(
            paneID: UUID(), runtime: branchRuntime, provider: .developerDefault, library: library
        )
        let sourcePane = NativeChatPaneStore(
            paneID: UUID(), runtime: sourceRuntime, provider: .developerDefault, library: library
        )
        branchPane.select(threadID: source.id); sourcePane.select(threadID: source.id)
        await profile.holdNextMint()

        XCTAssertTrue(branchPane.confirmBranch(try XCTUnwrap(branchPane.makeRetryConfirmation())))
        try await eventually { await profile.isMintHeld() }
        branchPane.cancel()
        sourcePane.draft = "Must not race the branch"
        XCTAssertFalse(sourcePane.send())

        XCTAssertEqual(branchPane.state, .idle)
        XCTAssertEqual(sourcePane.draft, "Must not race the branch")
        XCTAssertEqual(
            sourcePane.errorMessage,
            "That conversation is already responding in another Chat pane."
        )
        XCTAssertEqual(library.thread(id: source.id), source)
        let sourceRequestCount = await sourceRuntime.requestCount()
        XCTAssertEqual(sourceRequestCount, 0)

        await profile.releaseMint()
        await branchPane.drain().value
        let branchRequestCount = await branchRuntime.requestCount()
        XCTAssertEqual(branchRequestCount, 0, "An invalidated branch reached the provider")
        XCTAssertEqual(branchPane.selectedThreadID, source.id)
        XCTAssertEqual(library.threads.filter { $0.lineage?.parentThreadID == source.id }.count, 0,
                       "Cancellation before publication must not create a branch")
        XCTAssertEqual(library.thread(id: source.id), source)

        sourcePane.dismissError()
        XCTAssertTrue(sourcePane.send(), "The completed branch operation left its source reservation behind")
        let sourceRequest = try await sourceRuntime.nextRequest()
        XCTAssertEqual(sourceRequest.prompt, "Must not race the branch")
        sourcePane.cancel()
        await sourcePane.drain().value
    }

    func testDeleteWaitsForHeldBranchCommitThenDeletesOnlySourceWithoutLaunchingProvider() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Commit may win")])
        let deletion = try XCTUnwrap(library.makeDeleteConfirmation(threadID: source.id))
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)
        await storage.holdNext(.branchThread)
        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        try await eventually { await storage.isHeld() }

        let deleting = Task { try await library.delete(deletion) }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNotNil(library.thread(id: source.id))
        await storage.release()
        try await deleting.value

        XCTAssertNil(library.thread(id: source.id))
        XCTAssertEqual(library.threads.count, 1)
        XCTAssertEqual(library.threads.first?.lineage?.parentThreadID, source.id)
        XCTAssertNil(pane.selectedThreadID)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)
    }

    func testDeleteWinningBeforeBranchAdmissionConsumesPaneConfirmationAndCreatesNothing() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner), storage = ControlledChatStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Delete wins")])
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: NativeChatRuntimeStub(), provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)
        let branch = try XCTUnwrap(pane.makeRetryConfirmation())
        let deletion = try XCTUnwrap(library.makeDeleteConfirmation(threadID: source.id))
        await storage.holdNext(.deleteThread)
        let deleting = Task { try await library.delete(deletion) }
        try await eventually { await storage.isHeld() }

        XCTAssertNil(pane.selectedThreadID)
        XCTAssertFalse(pane.confirmBranch(branch))
        await storage.release()
        try await deleting.value

        XCTAssertNil(library.thread(id: source.id))
        XCTAssertTrue(library.threads.isEmpty)
    }

    func testConfirmationCannotCrossSelectionGenerationEvenAfterReturningToSource() async throws {
        let owner = LocalProfileID(), profile = ChatPaneProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let source = try await seedThread(library, messages: [(.user, "Stale token")])
        let other = try await library.createThread()
        let runtime = NativeChatRuntimeStub()
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: source.id)
        let confirmation = try XCTUnwrap(pane.makeRetryConfirmation())

        pane.select(threadID: other.id)
        pane.select(threadID: source.id)
        XCTAssertFalse(pane.confirmBranch(confirmation))
        XCTAssertEqual(library.threads.count, 2)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)
    }

    private func seedThread(
        _ library: NativeChatLibraryService,
        messages: [(NativeChatMessageRole, String)]
    ) async throws -> NativeChatThreadRecord {
        let thread = try await library.createThread()
        var index = 0
        while index < messages.count {
            guard messages[index].0 == .user else { throw NativeChatPaneStoreTestError.invalidSeed }
            let runtime = NativeChatRuntimeStub()
            let pane = NativeChatPaneStore(
                paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
            )
            pane.select(threadID: thread.id)
            pane.draft = messages[index].1
            guard pane.send() else { throw NativeChatPaneStoreTestError.invalidSeed }
            let request = try await runtime.nextRequest()
            if index + 1 < messages.count, messages[index + 1].0 == .assistant {
                await runtime.emit(
                    .completed(text: messages[index + 1].1, finishReason: "test-seed", usage: nil),
                    requestID: request.requestID
                )
                try await eventually { pane.state == .idle }
                index += 2
            } else {
                pane.cancel()
                await pane.drain().value
                index += 1
            }
            await pane.retire().value
            try await eventually { await library.drain(threadID: thread.id) }
        }
        return try XCTUnwrap(library.thread(id: thread.id))
    }

    private func eventually(timeout: Duration = .seconds(2), _ condition: @escaping @MainActor () async -> Bool) async throws {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: timeout)
        while !(await condition()) {
            guard clock.now < deadline else { throw NativeChatPaneStoreTestError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private enum NativeChatPaneStoreTestError: Error { case timedOut, invalidSeed }

private final class ChatPaneAdvancingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) { self.value = value }

    func next() -> Date {
        lock.withLock {
            defer { value.addTimeInterval(1) }
            return value
        }
    }
}

private func legacyPaneThread(content: String) throws -> NativeChatThreadRecord {
    let createdAt = Date(timeIntervalSince1970: 2_000_000_000)
    let messageAt = createdAt.addingTimeInterval(1)
    let message = try NativeChatMessageRecord(role: .user, content: content, createdAt: messageAt)
    return try NativeChatThreadRecord(
        revision: 1,
        title: "Legacy Chat",
        createdAt: createdAt,
        updatedAt: messageAt,
        messages: [message]
    )
}

private actor NativeChatRuntimeStub: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    private var cancellations: [String] = []
    private var cancellationInvocations: [String] = []
    private let requestArrivals: [XCTestExpectation]
    private let beforeCancellationRecord: ChatPaneAsyncGate?
    private let cancellationGate: ChatPaneAsyncGate?
    private let finishesOnCancel: Bool
    private let admitsBrowserFixture: Bool
    private let admitsWorkspaceFixture: Bool

    nonisolated func supportsBrowserOpening(for provider: NativeLocalProviderKind) -> Bool { admitsBrowserFixture }

    init(beforeCancellationRecord: ChatPaneAsyncGate? = nil, cancellationGate: ChatPaneAsyncGate? = nil,
         finishesOnCancel: Bool = true, admitsBrowserFixture: Bool = false, admitsWorkspaceFixture: Bool = false,
         requestArrivals: [XCTestExpectation] = []) {
        self.requestArrivals = requestArrivals
        self.beforeCancellationRecord = beforeCancellationRecord
        self.cancellationGate = cancellationGate
        self.finishesOnCancel = finishesOnCancel
        self.admitsBrowserFixture = admitsBrowserFixture
        self.admitsWorkspaceFixture = admitsWorkspaceFixture
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                            subscriptionBinding: NativeSubscriptionRunBinding?,
                            workspaceBinding: NativeWorkspaceRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        guard subscriptionBinding == nil, workspaceBinding == nil || admitsWorkspaceFixture else {
            return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
        }
        return events(for: request, toolHandler: toolHandler)
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest,
                            toolHandler: NativeWorkspaceToolHandler?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        guard request.workspace == nil || admitsWorkspaceFixture, request.browser == nil || admitsBrowserFixture else {
            return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.invalidRequest("Agent access is unavailable.")) }
        }
        return events(for: request)
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.register(request, continuation: continuation) }
        }
    }

    func cancel(requestID: String) async {
        if let beforeCancellationRecord { await beforeCancellationRecord.enter() }
        cancellationInvocations.append(requestID)
        if !cancellations.contains(requestID) { cancellations.append(requestID) }
        if let cancellationGate { await cancellationGate.enter() }
        if finishesOnCancel {
            streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled)
        }
    }

    func emit(_ event: NativeRuntimeEvent, requestID: String) {
        streams[requestID]?.yield(event)
        if case .completed = event { streams.removeValue(forKey: requestID)?.finish() }
        if case .fileProposal = event { streams.removeValue(forKey: requestID)?.finish() }
    }

    func fail(_ error: NativeClaudeReportedAPIError, requestID: String) {
        streams.removeValue(forKey: requestID)?.finish(throwing: error)
    }

    func fail(_ error: NativeRuntimeError, requestID: String) {
        streams.removeValue(forKey: requestID)?.finish(throwing: error)
    }

    func nextRequest(after requestID: String? = nil) async throws -> NativeRuntimeGenerateRequest {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(2))
        while true {
            if let request = requests.first(where: { requestID == nil || $0.requestID != requestID }) { return request }
            guard clock.now < deadline else { throw NativeChatPaneStoreTestError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func cancelledIDs() -> [String] { cancellations }
    func cancellationInvocationIDs() -> [String] { cancellationInvocations }
    func receivedRequests() -> [NativeRuntimeGenerateRequest] { requests }
    func requestCount() -> Int { requests.count }

    private func register(
        _ request: NativeRuntimeGenerateRequest,
        continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation
    ) {
        requests.append(request)
        streams[request.requestID] = continuation
        if requestArrivals.indices.contains(requests.count - 1) {
            requestArrivals[requests.count - 1].fulfill()
        }
    }
}

private actor ChatPaneProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
    func mintCount() -> UInt64 { sequence }
}

private actor MintBarrierChatProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    private var shouldHoldNextMint = false
    private var mintEntered = false
    private var mintReleased = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(_ owner: LocalProfileID) { self.owner = owner }

    func bootstrap() -> LocalProfileID { owner }

    func mintChatMutationID(for ownerID: LocalProfileID) async throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        if shouldHoldNextMint {
            shouldHoldNextMint = false
            mintEntered = true
            if !mintReleased {
                await withCheckedContinuation { releaseWaiters.append($0) }
            }
        }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }

    func holdNextMint() {
        shouldHoldNextMint = true
        mintEntered = false
        mintReleased = false
    }

    func isMintHeld() -> Bool { mintEntered }

    func releaseMint() {
        mintReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor ControlledChatStorage: NativeChatThreadStoring {
    private let base = NativeChatThreadMemoryStorage()
    private var nextLoadError: NativeChatLibraryError?
    private var targetKind: NativeChatMutationKind?
    private var targetError: NativeChatLibraryError?
    private var permanentFailureKind: NativeChatMutationKind?
    private var permanentFailure: NativeChatLibraryError?
    private var committedFailureKind: NativeChatMutationKind?
    private var committedFailure: NativeChatLibraryError?
    private var attempts: [(NativeChatMutationKind, NativeChatMutationID, Data)] = []
    private var entered = false
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        if let error = nextLoadError {
            nextLoadError = nil
            throw error
        }
        return try await base.load(ownerID: ownerID)
    }
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        attempts.append((mutation.kind, mutationID, try mutation.payloadDigest(digestSchemaVersion: .currentV3)))
        if targetKind == mutation.kind {
            let error = targetError
            entered = true
            if !released {
                await withCheckedContinuation { releaseWaiters.append($0) }
            }
            targetKind = nil; targetError = nil; entered = false; released = false
            if let error { throw error }
        }
        if permanentFailureKind == mutation.kind, let permanentFailure { throw permanentFailure }
        let result = try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
        if committedFailureKind == mutation.kind, let committedFailure { throw committedFailure }
        return result
    }
    /// Holds the next `kind` write; on release it fails with `error`, if given,
    /// before anything reaches the base storage.
    func holdNext(_ kind: NativeChatMutationKind, thenFailWith error: NativeChatLibraryError? = nil) {
        targetKind = kind; targetError = error; entered = false; released = false
    }
    func failNext(_ kind: NativeChatMutationKind, with error: NativeChatLibraryError) {
        targetKind = kind; targetError = error; entered = false; released = true
    }
    func failEvery(_ kind: NativeChatMutationKind, with error: NativeChatLibraryError) {
        permanentFailureKind = kind; permanentFailure = error
    }
    func clearPermanentFailure() {
        permanentFailureKind = nil; permanentFailure = nil
    }
    func commitThenFailEvery(_ kind: NativeChatMutationKind, with error: NativeChatLibraryError) {
        committedFailureKind = kind; committedFailure = error
    }
    func clearCommittedFailure() {
        committedFailureKind = nil; committedFailure = nil
    }
    func failNextLoad(with error: NativeChatLibraryError) { nextLoadError = error }
    func attemptedIDs(for kind: NativeChatMutationKind) -> [NativeChatMutationID] {
        attempts.compactMap { $0.0 == kind ? $0.1 : nil }
    }
    func attemptedPayloadDigests(for kind: NativeChatMutationKind) -> [Data] {
        attempts.compactMap { $0.0 == kind ? $0.2 : nil }
    }
    func isHeld() -> Bool { entered }
    func release() {
        released = true
        let waiters = releaseWaiters; releaseWaiters.removeAll(); waiters.forEach { $0.resume() }
    }
}

private actor BranchBarrierChatStorage: NativeChatThreadStoring {
    private let base = NativeChatThreadMemoryStorage()
    private let targetCount: Int
    private var entered = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(count: Int) { targetCount = count }

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        try await base.load(ownerID: ownerID)
    }

    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        if mutation.kind == .branchThread {
            entered += 1
            if entered < targetCount {
                await withCheckedContinuation { waiters.append($0) }
            } else {
                let pending = waiters; waiters.removeAll(); pending.forEach { $0.resume() }
            }
        }
        return try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
    }
}

private actor EvolvedUncertainBranchStorage: NativeChatThreadStoring {
    private var base = NativeChatThreadMemoryStorage()
    private var attempts = 0
    private var injected = false

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        try await base.load(ownerID: ownerID)
    }

    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        guard case .branch(let intent) = mutation else {
            return try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
        }
        attempts += 1
        guard !injected else {
            return try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
        }
        injected = true
        let committed = try await base.mutate(
            ownerID: ownerID, mutationID: mutationID, mutation: mutation
        )
        let branch = try XCTUnwrap(committed.document.threads.first { $0.id == intent.branchID })
        let nextMilliseconds = branch.updatedAtMilliseconds + 1
        let answer = try NativeChatMessageRecord(
            id: UUID(), role: .assistant, content: "Already durable",
            createdAtMilliseconds: nextMilliseconds
        )
        let appendID = try NativeChatMutationID(sequence: intent.mutationID.sequence + 1)
        let evolved = try await base.mutate(
            ownerID: ownerID,
            mutationID: appendID,
            mutation: .append(
                threadID: branch.id,
                expectedThreadRevision: branch.revision,
                message: answer,
                updatedAt: Date(timeIntervalSince1970: Double(nextMilliseconds) / 1_000),
                expectedGeneration: committed.document.generation
            )
        )
        let compacted = try NativeChatLibraryDocument(
            ownerID: ownerID,
            generation: evolved.document.generation,
            mutationReceiptFloor: intent.mutationID.sequence,
            mutationReceipts: evolved.document.mutationReceipts.filter {
                $0.mutationID.sequence > intent.mutationID.sequence
            },
            threads: evolved.document.threads
        )
        base = NativeChatThreadMemoryStorage(document: compacted)
        throw NativeChatLibraryError.unavailable
    }

    func branchAttempts() -> Int { attempts }
}

private actor ChatPaneAsyncGate {
    private var entered = false, released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private let entry: XCTestExpectation?

    init(entry: XCTestExpectation? = nil) {
        self.entry = entry
    }

    func enter() async {
        if !entered { entry?.fulfill() }
        entered = true
        let waiters = entryWaiters; entryWaiters.removeAll(); waiters.forEach { $0.resume() }
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
    }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }
    func release() {
        released = true
        let waiters = releaseWaiters; releaseWaiters.removeAll(); waiters.forEach { $0.resume() }
    }
}
