import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkWorkspaceTests: XCTestCase {
    func testRouterKeepsExactProjectAcrossSequentialPhoneRunsUntilLinkEnds() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-phone-router-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let projectURL = root.appendingPathComponent("Synthetic project", isDirectory: true)
        let libraryURL = root.appendingPathComponent("library", isDirectory: true)
        for directory in [projectURL, libraryURL] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        let owner = LocalProfileID()
        let budget = ProjectResourceBudget()
        let bookmarks = PhoneRouterBookmarks(project: projectURL)
        let storage = ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget)
        let access = ProjectAccessService(storage: storage, bookmarks: bookmarks, budget: budget, profileID: owner)
        _ = try await access.loadProfile()
        let seedWindow = UUID()
        let seedSelection = try await access.prepareSelection(pickerURL: projectURL, windowID: seedWindow,
            requestID: UUID(), persistence: .rememberedWithAgentReading)
        _ = try await access.publishSelection(seedSelection)
        try await access.acknowledgeSelection(seedSelection)
        addTeardownBlock { try await access.closeWindow(seedWindow) }
        let records = try await access.rememberedGrants()
        let record = try XCTUnwrap(records.first)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(projectURL, displayName: record.displayName))
        let services = NativeProjectServices(profileID: owner, budget: budget, access: access,
            readerFactory: { _ in RecoveryReaderStub(label: "phone-router", gates: RecoveryTestGates()) })
        let library = NativeChatLibraryService(ownerID: owner, profile: LinkedPhoneWorkspaceProfile(owner: owner),
            storage: NativeChatFolderThreadStorage(rootURL: libraryURL, owner: owner))
        await library.load()
        XCTAssertEqual(library.state, .ready)
        // A recent project chat triggers the old foreground auto-restore race
        // when a new background workspace binds its library before its project.
        let recent = try await library.createThread(project: reference)
        let runtime = LinkedPhoneWorkspaceRuntime()
        let provider = NativeLocalModelProvider(kind: .ollama, providerId: "ollama", modelId: "synthetic-phone",
                                                baseUrl: "http://127.0.0.1:3410")
        let router = NativeSettingsWorkspaceRouter(activateForNotification: {}, resolvePhoneProjectReference: { grant in
            guard grant == record else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
            return reference
        })
        let host = NativeDeviceLinkHost(storage: PhoneRouterUnusedSecretStorage())
        let quit = NativeQuitCoordinator(present: { _, _ in XCTFail("This fixture never requests application quit") })
        let stop = NativeAgentRunStopCoordinator()
        let notifications = NativeChatNotificationCoordinator(center: NativeInertChatNotificationCenter(),
            isActive: { true }, isEnabled: { _ in false })
        var assemblies: [WorkspaceStore] = []
        var modelAvailable = true
        let makeWorkspace: @MainActor (NativeChatLibraryService, NativeProjectServices) -> WorkspaceStore = { library, services in
            let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
                chatConfiguration: {
                    guard modelAvailable else { throw NativeModelConnectionError.notConfigured }
                    return NativeModelConfiguration(provider: provider)
                },
                agentApprovalSettings: NativeAgentApprovalSettings(), chatApprovalPreferences: NativeChatApprovalPreferences(),
                isLinkedPhoneWorkspace: true)
            workspace.nativeCloseIsProtected = { true }
            workspace.nativeCompositionIsClear = { true }
            workspace.configureAgentLeases(projectServices: services)
            // Match the app factory ordering; assigning projects must not race
            // an automatic restore of the most recent foreground conversation.
            workspace.bindChatLibrary(library)
            XCTAssertNil(workspace.focusedChatThreadID)
            workspace.projects = services.makeWindow()
            assemblies.append(workspace)
            return workspace
        }
        addTeardownBlock { @MainActor in
            router.endPhoneChatAccess(.link("synthetic-router-link"))
            for workspace in assemblies { _ = await workspace.finishNativeClose()?.value }
        }
        func request(_ id: String, threadID: UUID?) -> NativePhoneRunRequest {
            .init(id: id, chatID: "synthetic-router-chat", projectID: record.id.rawValue.uuidString.lowercased(),
                  mode: .askForApproval, prompt: id, threadID: threadID, linkID: "synthetic-router-link")
        }
        func start(_ request: NativePhoneRunRequest) async throws -> NativePhoneRunHandle {
            try await router.startPhoneRun(request, profileID: owner, projectServices: services, library: library,
                host: host, quit: quit, agentStop: stop, notifications: notifications,
                makeWorkspace: makeWorkspace, isCurrent: { true })
        }

        let first = try await start(request("first synthetic request", threadID: nil))
        XCTAssertNotEqual(first.threadID, recent.id)
        let workspace = try XCTUnwrap(assemblies.first)
        let projects = try XCTUnwrap(workspace.projects)
        let selection = try XCTUnwrap(projects.selection)
        XCTAssertEqual(selection.grantID, record.id)
        try await access.closeWindow(seedWindow)
        try first.begin()
        await runtime.releaseReply()
        let firstEvents = try await collect(first.events)
        XCTAssertEqual(firstEvents.compactMap { event -> NativeDeviceLinkBody.FinishReason? in
            if case .finished(let reason) = event { return reason }; return nil
        }, [.complete])
        XCTAssertFalse(workspace.isClosed)
        XCTAssertEqual(projects.selection, selection)
        XCTAssertEqual(bookmarks.counts().stops, 0)

        let second = try await start(request("second synthetic request", threadID: first.threadID))
        XCTAssertEqual(second.threadID, first.threadID)
        XCTAssertEqual(assemblies.count, 1, "A phone chat owns one workspace across completed runs")
        XCTAssertTrue(assemblies.first === workspace)
        XCTAssertTrue(workspace.projects === projects)
        XCTAssertEqual(projects.selection, selection)
        try second.begin()
        let secondEvents = try await collect(second.events)
        XCTAssertEqual(secondEvents.compactMap { event -> NativeDeviceLinkBody.FinishReason? in
            if case .finished(let reason) = event { return reason }; return nil
        }, [.complete])
        let requests = await runtime.requests
        XCTAssertEqual(requests.map(\.prompt), ["first synthetic request", "second synthetic request"])
        XCTAssertTrue(requests.allSatisfy { $0.workspace?.projectName == reference.displayName })
        XCTAssertEqual(projects.selection, selection)
        XCTAssertEqual(bookmarks.counts().starts, 1)
        XCTAssertEqual(bookmarks.counts().stops, 0)

        modelAvailable = false
        do {
            _ = try await start(request("no model available", threadID: first.threadID))
            XCTFail("Expected admission to fail before a run started")
        } catch let failure as NativePhoneRunAdmissionError {
            XCTAssertEqual(failure.reason, .modelUnavailable)
        }
        let requestsAfterRejection = await runtime.requests
        XCTAssertEqual(requestsAfterRejection.count, 2)

        router.endPhoneChatAccess(.link("synthetic-router-link"))
        XCTAssertTrue(workspace.isClosed)
        let drained = await workspace.finishClosedWindowCleanup()
        XCTAssertTrue(drained)
        XCTAssertNil(projects.selection)
        XCTAssertEqual(bookmarks.counts().stops, 1)
        let remaining = try await access.rememberedGrants()
        XCTAssertEqual(remaining, [record], "Ending a link releases live access without forgetting user consent")
    }

    func testUpdateProceedsWithRetainedFinishedApproveForMeLinkedPhoneChat() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-78q-update-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let projectURL = root.appendingPathComponent("test", isDirectory: true)
        let libraryURL = root.appendingPathComponent("library", isDirectory: true)
        for directory in [projectURL, libraryURL] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        let owner = LocalProfileID()
        let budget = ProjectResourceBudget()
        let bookmarks = PhoneRouterBookmarks(project: projectURL)
        let storage = ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget)
        let access = ProjectAccessService(storage: storage, bookmarks: bookmarks, budget: budget, profileID: owner)
        _ = try await access.loadProfile()
        let services = NativeProjectServices(profileID: owner, budget: budget, access: access,
            readerFactory: { _ in RecoveryReaderStub(label: "78q-update", gates: RecoveryTestGates()) })
        let library = NativeChatLibraryService(ownerID: owner, profile: LinkedPhoneWorkspaceProfile(owner: owner),
            storage: NativeChatFolderThreadStorage(rootURL: libraryURL, owner: owner))
        await library.load()
        XCTAssertEqual(library.state, .ready)

        // Mirror the visible foreground window: project "test", Approve for me, Code tab open and empty.
        let approvals = NativeAgentApprovalSettings()
        approvals.setMode(.approveForMe)
        let foreground = WorkspaceStore(agentApprovalSettings: approvals,
                                        chatApprovalPreferences: NativeChatApprovalPreferences())
        foreground.nativeCloseIsProtected = { true }
        foreground.nativeCompositionIsClear = { true }
        foreground.configureAgentLeases(projectServices: services)
        foreground.bindChatLibrary(library)
        let fgProjects = services.makeWindow()
        foreground.projects = fgProjects
        let openReq = try XCTUnwrap(fgProjects.chooseFolder())
        fgProjects.pickerCompleted(.success([projectURL]), request: openReq)
        fgProjects.rememberAccess = true
        fgProjects.confirmConsent()
        await fgProjects.waitForOpening()
        let fgSelection = try XCTUnwrap(fgProjects.selection, fgProjects.errorMessage ?? "Foreground project did not open")
        XCTAssertTrue(fgSelection.persistence.isRemembered)
        let grants = try await access.rememberedGrants()
        let record = try XCTUnwrap(grants.first)
        let reference = try XCTUnwrap(foreground.selectedChatProject)
        foreground.select(.code)

        let runtime = LinkedPhoneWorkspaceRuntime()
        let provider = NativeLocalModelProvider(kind: .ollama, providerId: "ollama", modelId: "synthetic-phone",
                                                baseUrl: "http://127.0.0.1:3410")
        let router = NativeSettingsWorkspaceRouter(activateForNotification: {}, resolvePhoneProjectReference: { grant in
            guard grant == record else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
            return reference
        })
        let host = NativeDeviceLinkHost(storage: PhoneRouterUnusedSecretStorage())
        let quit = NativeQuitCoordinator(present: { _, _ in XCTFail("No unsaved changes expected") })
        let stop = NativeAgentRunStopCoordinator()
        let notifications = NativeChatNotificationCoordinator(center: NativeInertChatNotificationCenter(),
            isActive: { true }, isEnabled: { _ in false })
        quit.register(id: fgProjects.windowID, owner: foreground,
            refusalReason: { [weak foreground] in foreground?.nativeQuitRefusalReason },
            prepareForUpdate: { [weak foreground] in foreground?.prepareForNativeUpdate() },
            prepare: { [weak foreground] in foreground?.prepareForNativeQuit() })

        // Mirror FusionMacApp.makeLinkedPhoneWorkspace: headless phone workspace without manual nativeCloseIsProtected.
        var phoneWorkspaces: [WorkspaceStore] = []
        let makeWorkspace: @MainActor (NativeChatLibraryService, NativeProjectServices) -> WorkspaceStore = { library, services in
            let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
                agentApprovalSettings: approvals, chatApprovalPreferences: NativeChatApprovalPreferences(),
                isLinkedPhoneWorkspace: true)
            workspace.configureAgentLeases(projectServices: services)
            workspace.bindChatLibrary(library)
            workspace.projects = services.makeWindow()
            phoneWorkspaces.append(workspace)
            return workspace
        }
        addTeardownBlock { @MainActor in
            router.endPhoneChatAccess(.all)
            _ = await foreground.finishNativeClose()?.value
            for workspace in phoneWorkspaces { _ = await workspace.finishNativeClose()?.value }
        }

        let request = NativePhoneRunRequest(
            id: "78q-run", chatID: "78q-chat",
            projectID: record.id.rawValue.uuidString.lowercased(),
            mode: .approveForMe, prompt: "what files are in this project?",
            threadID: nil, linkID: "lost-phone-link"
        )
        let handle = try await router.startPhoneRun(request, profileID: owner, projectServices: services, library: library,
            host: host, quit: quit, agentStop: stop, notifications: notifications,
            makeWorkspace: makeWorkspace, isCurrent: { true })
        try handle.begin()
        await runtime.releaseReply()
        let events = try await collect(handle.events)
        XCTAssertEqual(events.compactMap { event -> NativeDeviceLinkBody.FinishReason? in
            if case .finished(let reason) = event { return reason }; return nil
        }, [.complete])
        // Allow the run observer's defer block to invoke onFinish() and releaseLinkedPhoneRunAccess().
        await Task.yield()

        // The link was lost on the phone without unlinking on Mac, so the phone workspace stays retained.
        let phoneWorkspace = try XCTUnwrap(phoneWorkspaces.first)
        XCTAssertFalse(phoneWorkspace.isClosed)
        XCTAssertTrue(phoneWorkspace.nativeCloseIsProtected())

        let accepted = expectation(description: "update termination accepted")
        var didAccept = false
        let decision = quit.requestTermination(forUpdate: true, prepareToAccept: { true }, reply: { value in
            didAccept = value
            accepted.fulfill()
        })
        XCTAssertEqual(decision, .terminateLater, "Unexpected refusal: \(quit.errorMessage ?? "nil")")
        await fulfillment(of: [accepted], timeout: 5)
        XCTAssertTrue(didAccept, "Update termination failed: \(quit.errorMessage ?? "nil")")
        XCTAssertNil(quit.errorMessage)

        // Real windowed workspaces remain closed-protected until attached to a window.
        let unattached = WorkspaceStore()
        XCTAssertNil(unattached.prepareForNativeUpdate())
    }

    func testLinkedPhonesOpenFolderRemembersProjectAndRefreshesAvailableList() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-linked-phones-open-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let projectURL = root.appendingPathComponent("Synthetic project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

        let owner = LocalProfileID()
        let budget = ProjectResourceBudget()
        let bookmarks = PhoneRouterBookmarks(project: projectURL)
        let storage = ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget)
        let access = ProjectAccessService(storage: storage, bookmarks: bookmarks, budget: budget, profileID: owner)
        _ = try await access.loadProfile()
        let services = NativeProjectServices(profileID: owner, budget: budget, access: access,
            readerFactory: { _ in RecoveryReaderStub(label: "linked-phones-open", gates: RecoveryTestGates()) })

        let router = NativeSettingsWorkspaceRouter()
        XCTAssertFalse(router.canManageFolderAccess)
        XCTAssertFalse(router.openProject())

        let workspace = WorkspaceStore(agentApprovalSettings: NativeAgentApprovalSettings(),
                                       chatApprovalPreferences: NativeChatApprovalPreferences())
        let projects = services.makeWindow()
        workspace.projects = projects
        addTeardownBlock { @MainActor in
            router.unregister(workspace: workspace)
            _ = await workspace.finishNativeClose()?.value
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }
        router.register(window: window, workspace: workspace)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)

        let host = NativeDeviceLinkHost(storage: PhoneRouterUnusedSecretStorage())
        let connection = NativeConnectionStore(
            client: LinkedPhonesInertAuthClient(),
            vault: LinkedPhonesInertVault(),
            metadata: LinkedPhonesInertMetadata(),
            browser: LinkedPhonesInertBrowser()
        )
        host.bind(connection: connection, profileID: owner, projects: {
            try await NativeSettingsWorkspaceRouter.phoneProjects(profileID: owner, projectServices: services)
        }, start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        await host.refreshProjects()
        XCTAssertTrue(host.availableProjects.isEmpty)
        XCTAssertTrue(router.canManageFolderAccess)

        // Run the exact action wired to the Linked phones empty-state "Open a Project" button.
        let view = NativeLinkedPhonesSettingsView(
            host: host,
            canOpenFolder: router.canManageFolderAccess,
            onOpenFolder: { _ = router.openProject() }
        )
        XCTAssertTrue(view.canOpenFolder)
        view.onOpenFolder?()
        XCTAssertTrue(projects.isChoosingFolder)
        XCTAssertTrue(projects.rememberAccess, "Linked phones Open a Project flow must default Remember this project on")

        let request = try XCTUnwrap(projects.requestID)
        projects.pickerCompleted(.success([projectURL]), request: request)
        XCTAssertTrue(projects.isShowingConsent)
        XCTAssertTrue(projects.rememberAccess)

        projects.confirmConsent()
        await projects.waitForOpening()
        XCTAssertEqual(projects.remembered.count, 1)

        await host.refreshProjects()
        XCTAssertEqual(host.availableProjects.map(\.name), ["Synthetic project"])
        XCTAssertEqual(host.availableProjects.first?.isAllowed, false)
    }

    func testPhonePromptUsesExactProjectWithoutReadingTheFocusedDraft() async throws {
        // The chat and project writers require owner-verified temporary storage.
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-device-link-workspace-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let projectURL = root.appendingPathComponent("Synthetic project", isDirectory: true)
        let libraryURL = root.appendingPathComponent("Chat library", isDirectory: true)
        for directory in [projectURL, libraryURL] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        let metadata = SelectedProjectMetadataAccess(gates: RecoveryTestGates())
        let owner = try await metadata.loadProfile()
        let profile = LinkedPhoneWorkspaceProfile(owner: owner)
        let storage = NativeChatFolderThreadStorage(rootURL: libraryURL, owner: owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        XCTAssertEqual(library.state, .ready)

        let runtime = LinkedPhoneWorkspaceRuntime()
        let provider = NativeLocalModelProvider(kind: .ollama, providerId: "ollama", modelId: "synthetic-phone",
                                                baseUrl: "http://127.0.0.1:3410")
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
            agentApprovalSettings: NativeAgentApprovalSettings(), chatApprovalPreferences: NativeChatApprovalPreferences(),
            isLinkedPhoneWorkspace: true)
        addTeardownBlock { @MainActor in _ = await workspace.finishNativeClose()?.value }
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)

        let projects = ProjectWindowStore(access: metadata,
            reader: RecoveryReaderStub(label: "linked-phone-workspace", gates: RecoveryTestGates()),
            budget: ProjectResourceBudget())
        workspace.projects = projects
        projects.pickerCompleted(.success([projectURL]), request: try XCTUnwrap(projects.chooseFolder()))
        projects.rememberAccess = true
        projects.confirmConsent()
        await projects.waitForOpening()

        let selection = try XCTUnwrap(projects.selection, projects.errorMessage ?? "The fixture project did not open.")
        let reference = try XCTUnwrap(workspace.selectedChatProject)
        XCTAssertEqual(selection.profileID, owner)
        XCTAssertTrue(selection.persistence.isRemembered)
        XCTAssertTrue(selection.allowsAgentReading)
        let exactGrant = selection.grantID.rawValue.uuidString.lowercased()
        let prompt = "Summarize this synthetic project."
        func request(projectID: String) -> NativePhoneRunRequest {
            .init(id: UUID().uuidString.lowercased(), chatID: "synthetic-phone-chat",
                  projectID: projectID, mode: .fullAccessV2, prompt: prompt, threadID: nil)
        }

        do {
            _ = try await workspace.startLinkedPhoneRun(request(projectID: UUID().uuidString.lowercased()),
                isCurrent: { true }, decideLocally: { _, _, _ in false })
            XCTFail("An unrelated project identifier must be refused")
        } catch let failure as NativePhoneRunAdmissionError {
            XCTAssertEqual(failure.reason, .projectUnavailable)
        }

        let foreground = WorkspaceStore()
        foreground.nativeCompositionIsClear = { true }
        foreground.nativeCloseIsProtected = { true }
        foreground.bindChatLibrary(library)
        defer { _ = foreground.finishNativeClose() }
        let localThread = try await library.createThread()
        foreground.selectChat(threadID: localThread.id)
        let focusedPane = foreground.layout.focusedPaneID
        let foregroundChat = try XCTUnwrap(foreground.chatStore(for: focusedPane))
        let localDraft = "Synthetic draft already open on the Mac."
        foregroundChat.draft = localDraft
        XCTAssertEqual(foregroundChat.draft, localDraft)

        let handle = try await workspace.startLinkedPhoneRun(request(projectID: exactGrant),
            isCurrent: { true }, decideLocally: { _, _, _ in false })
        defer { handle.stop() }
        XCTAssertEqual(workspace.focusedChatThreadID, handle.threadID)
        XCTAssertEqual(library.thread(id: handle.threadID)?.project, reference)
        XCTAssertEqual(workspace.chatApprovalMode(for: workspace.layout.focusedPaneID), .askForApproval)
        let preparedRequests = await runtime.requests
        XCTAssertTrue(preparedRequests.isEmpty, "Preparing a phone chat must wait for the host to save its mapping")

        try handle.begin()
        XCTAssertEqual(workspace.agentAccess(for: workspace.layout.focusedPaneID).approvalMode, .fullAccess)
        XCTAssertEqual(foreground.layout.focusedPaneID, focusedPane)
        XCTAssertEqual(foregroundChat.selectedThreadID, localThread.id)
        XCTAssertEqual(foregroundChat.draft, localDraft)
        let sameChat = NativePhoneRunRequest(id: "same-chat-run", chatID: "synthetic-phone-chat",
            projectID: exactGrant, mode: .askForApproval, prompt: "Another synthetic request.", threadID: handle.threadID)
        do {
            _ = try await workspace.startLinkedPhoneRun(sameChat, isCurrent: { true }, decideLocally: { _, _, _ in false })
            XCTFail("Only this active conversation should refuse an overlapping run")
        } catch let failure as NativePhoneRunAdmissionError {
            XCTAssertEqual(failure.reason, .runBusy)
        }
        await runtime.releaseReply()
        let events = try await collect(handle.events)
        var reply = ""
        var finishes: [NativeDeviceLinkBody.FinishReason] = []
        for event in events {
            switch event {
            case .reply(let text): reply += text
            case .finished(let reason): finishes.append(reason)
            case .approval, .approvalEnded: XCTFail("The fixture requested no tool approval")
            }
        }
        XCTAssertEqual(reply, LinkedPhoneWorkspaceRuntime.answer)
        XCTAssertEqual(finishes, [.complete])

        let requests = await runtime.requests
        XCTAssertEqual(requests.map(\.prompt), [prompt])
        XCTAssertEqual(requests.first?.workspace?.projectName, reference.displayName)
        XCTAssertEqual(requests.first?.workspace?.allowsOutsidePaths, true)
        XCTAssertEqual(Set(library.threads.map(\.id)), [localThread.id, handle.threadID])
        XCTAssertEqual(foregroundChat.draft, localDraft)
        XCTAssertEqual(workspace.chatStore(for: workspace.layout.focusedPaneID)?.draft, "")
        XCTAssertEqual(library.thread(id: handle.threadID)?.executions.last?.status, .complete)
        XCTAssertEqual(workspace.chatApprovalMode(for: workspace.layout.focusedPaneID), .askForApproval)
        let saved = try await storage.syncSnapshot(threadID: handle.threadID)
        XCTAssertEqual(saved.messages.map(\.text), [prompt, LinkedPhoneWorkspaceRuntime.answer])
    }

    // MARK: - A chat from the library list

    func testRouterContinuesOnlyAListedChatOfTheNamedProject() async throws {
        let f = try await makeNamedChats()
        let made = try await f.makeListedChat(project: f.reference)
        let elsewhere = try await f.makeListedChat(project: XCTUnwrap(NativeChatProjectReference.forFolder(
            URL(fileURLWithPath: "/synthetic/other", isDirectory: true), displayName: "Other")))
        let projectless = try await f.makeListedChat(project: nil)
        let archived = try await f.makeListedChat(project: f.reference)
        try await f.library.setListFlag(threadID: archived.id, revision: XCTUnwrap(f.library.thread(id: archived.id)?.revision),
                                        flag: .archived, value: true)
        let count = f.library.threads.count

        for (name, thread) in [("unknown", UUID()), ("other project", elsewhere.id), ("no project", projectless.id),
                               ("archived", archived.id)] {
            await f.expect(.chatUnavailable, name) { _ = try await f.start(thread) }
        }
        // The project comes first, also when the chat is unknown.
        for thread in [made.id, UUID()] {
            await f.expect(.projectUnavailable, "unknown project") { _ = try await f.start(thread, project: UUID()) }
        }
        XCTAssertEqual(f.library.threads.count, count, "No replacement chat is made")
        XCTAssertTrue(f.workspaces.list.isEmpty)

        let first = try await f.start(made.id)
        XCTAssertEqual(first.threadID, made.id)
        await f.expect(.runBusy, "while a run is prepared") { _ = try await f.start(made.id, link: "second-link") }
        try first.begin()
        await f.runtime.releaseReply()
        _ = try await collect(first.events)
        // Another linked device goes on in the same chat.
        let second = try await f.start(made.id, link: "second-link")
        XCTAssertEqual(second.threadID, made.id)
        XCTAssertEqual(f.workspaces.list.count, 1)
        try second.begin()
        _ = try await collect(second.events)
        f.router.endPhoneChatAccess(.link("first-link"))
        XCTAssertFalse(try XCTUnwrap(f.workspaces.list.first).isClosed, "The second device used the chat last")
        f.router.endPhoneChatAccess(.link("second-link"))
        XCTAssertTrue(try XCTUnwrap(f.workspaces.list.first).isClosed)
    }

    func testProjectlessPhoneReplyUsesOriginalThreadWithoutProjectAccess() async throws {
        let model = try await makeNamedChatModels([.init(id: "synthetic-phone", displayName: "Synthetic phone")])
        let f = try await makeNamedChats(models: model, allowsProjectless: true)
        let original = try await f.makeListedChat(project: nil)
        let unrelated = try await f.makeListedChat(project: f.reference)
        try model.models.initializeLibrary(f.library)
        let key = NativeChatModelSelectionKey(ownerID: f.owner, threadID: original.id)
        try model.models.selectProvider(.llamacpp, for: key)
        try model.models.selectModel("synthetic-phone", local: model.local, chat: key)
        let initial = f.library.threads.map(\.id).sorted { $0.uuidString < $1.uuidString }

        for id in ["first", "second"] {
            let handle = try await f.startProjectless(original.id, link: id)
            XCTAssertEqual(handle.threadID, original.id)
            XCTAssertNil(f.workspaces.list.last?.projects?.selection)
            try handle.begin()
            await f.runtime.releaseReply()
            let result = try await collect(handle.events)
            XCTAssertTrue(result.contains { if case .finished(.complete) = $0 { true } else { false } })
            XCTAssertFalse(result.contains { if case .approval = $0 { true } else { false } })
        }
        XCTAssertEqual(f.library.threads.map(\.id).sorted { $0.uuidString < $1.uuidString }, initial)
        let saved = try XCTUnwrap(f.library.thread(id: original.id))
        XCTAssertEqual(saved.messages.map(\.role), [.user, .assistant, .user, .assistant])
        XCTAssertTrue(f.library.thread(id: unrelated.id)?.messages.isEmpty == true)
        XCTAssertEqual(f.workspaces.list.count, 2)
        XCTAssertTrue(f.workspaces.list.allSatisfy(\.isClosed))
        let requests = await f.runtime.requests
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertNil(request.workspace)
            XCTAssertNil(request.fileAssistance)
            XCTAssertNil(request.memory)
            XCTAssertNil(request.browserBinding)
            XCTAssertNil(request.extensionBinding)
            XCTAssertTrue(request.attachments.isEmpty)
        }
        XCTAssertEqual(f.resolved.count, 0)
    }

    func testLinkedPhoneNeverReceivesSplitOrCompletedInternalHandoff() async throws {
        let model = try await makeNamedChatModels([.init(id: "synthetic-phone", displayName: "Synthetic phone")])
        let f = try await makeNamedChats(models: model, allowsProjectless: true)
        let thread = try await f.makeListedChat(project: nil)
        try model.models.initializeLibrary(f.library)
        let key = NativeChatModelSelectionKey(ownerID: f.owner, threadID: thread.id)
        try model.models.selectProvider(.llamacpp, for: key)
        try model.models.selectModel("synthetic-phone", local: model.local, chat: key)
        let handle = try await f.startProjectless(thread.id)
        try handle.begin()
        var received: [String] = []
        var finish: NativeDeviceLinkBody.FinishReason?
        let receive = Task { @MainActor in
            for await event in handle.events {
                if case .reply(let part) = event { received.append(part) }
                if case .finished(let reason) = event { finish = reason }
            }
        }
        defer { receive.cancel() }
        let prefix = "Visible reply.\n"
        let block = "<fusion-task-handoff>\nSynthetic internal detail\n</fusion-task-handoff>\n"
        let firstPart = prefix + block.prefix(12)
        try await f.runtime.injectReply(.delta(firstPart))
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while received.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(received.joined(), "Visible reply.", "A marker and its separator must stay private")
        try await f.runtime.injectReply(.delta(String(block.dropFirst(12))))
        let restoredText = "Back to the answer."
        try await f.runtime.injectReply(.completed(text: prefix + block + restoredText, finishReason: "stop", usage: nil))
        let finishDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while finish == nil && ContinuousClock.now < finishDeadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(finish, .complete)
        XCTAssertEqual(received.joined(), prefix + restoredText)
    }

    func testProjectlessPhoneReplyRefusesStaleBusyAndProjectThreads() async throws {
        let model = try await makeNamedChatModels([.init(id: "synthetic-phone", displayName: "Synthetic phone")])
        let f = try await makeNamedChats(models: model, allowsProjectless: true)
        let valid = try await f.makeListedChat(project: nil)
        let moved = try await f.makeListedChat(project: f.reference)
        try model.models.initializeLibrary(f.library)
        let key = NativeChatModelSelectionKey(ownerID: f.owner, threadID: valid.id)
        try model.models.selectProvider(.llamacpp, for: key)
        try model.models.selectModel("synthetic-phone", local: model.local, chat: key)
        let archived = try await f.makeListedChat(project: nil)
        try await f.library.setListFlag(threadID: archived.id, revision: archived.revision, flag: .archived, value: true)
        for id in [moved.id, archived.id, UUID()] {
            await f.expect(.chatUnavailable, "not an available projectless thread") { _ = try await f.startProjectless(id) }
        }
        await f.expect(.approvalModeForbidden, "tools-free mode required") {
            _ = try await f.startProjectless(valid.id, mode: .fullAccessV2)
        }
        let held = try await f.startProjectless(valid.id)
        await f.expect(.runBusy, "already reserved") { _ = try await f.startProjectless(valid.id, link: "other-link") }
        try await f.library.setListFlag(threadID: valid.id, revision: valid.revision, flag: .archived, value: true)
        XCTAssertThrowsError(try held.begin())
        XCTAssertTrue(f.workspaces.list.allSatisfy(\.isClosed))
        let requests = await f.runtime.requests
        XCTAssertTrue(requests.isEmpty)
    }

    #if DEBUG && !FUSION_RELEASE_BUILD
    func testLinkedMacSettingsExposeOnlySharedSavedProjectsAndHistoryOverLoopback() async throws {
        try await checkLinkedMacSettings(send: false)
    }

    func testLinkedMacSettingsSendOnceIntoExistingSharedChatOverLoopback() async throws {
        try await checkLinkedMacSettings(send: true)
    }

    func testLinkedMacSettingsStopAnExistingSharedReplyOverLoopback() async throws {
        try await checkLinkedMacSettings(send: true, stop: true)
    }

    func testLinkedMacSettingsReviewTheSameFileActionsOnBothMacs() async throws {
        try await checkLinkedMacSettings(send: true, review: true)
    }

    func testLinkedMacSettingsRunsARealCommandOnlyAfterRemoteApproval() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_LINKED_COMMAND_PROOF"] == "1" else {
            throw XCTSkip("Run the dedicated proof without a surrounding test sandbox.")
        }
        try await checkLinkedMacSettings(send: true, commandReview: true)
    }

    func testLinkedMacSettingsCreatesAChatInTheSharedProjectOverLoopback() async throws {
        try await checkLinkedMacSettings(send: true, create: true)
    }

    func testLinkedMacSettingsCreatesAChatWithoutAProjectOverLoopback() async throws {
        try await checkLinkedMacSettings(send: true, create: true, withoutProject: true)
    }

    private enum SharingChange { case pause, off, unpair, unshare }

    func testLinkedMacPauseRefusesNewActionsAndLeavesTheHostReplyRunning() async throws {
        try await checkLinkedMacSettings(send: true, revoke: .pause)
    }

    func testLinkedMacOffRefusesNewActionsAndLeavesTheHostReplyRunning() async throws {
        try await checkLinkedMacSettings(send: true, revoke: .off)
    }

    func testLinkedMacUnpairRefusesNewActionsAndLeavesTheHostReplyRunning() async throws {
        try await checkLinkedMacSettings(send: true, revoke: .unpair)
    }

    func testLinkedMacUnshareRefusesNewActionsAndLeavesTheHostReplyRunning() async throws {
        try await checkLinkedMacSettings(send: true, revoke: .unshare)
    }

    func testPoint6MatchingWordsRegisterOneSettingsPairWithWeb() async throws {
        try await withPoint6SettingsPair(phase: "part1-pair") { fixture, pair in
            let requests = try fixture.requests(in: "part1-pair")
            let votes = requests.filter { $0.action == "approve" && $0.reachedRelay == true }
            XCTAssertEqual(Set(votes.compactMap(\.side)), ["host", "guest"])
            XCTAssertTrue(votes.allSatisfy { (200...299).contains($0.status ?? 0) })
            XCTAssertTrue(pair.hostLink.isDirectConnected)
            XCTAssertTrue(pair.guestLink.isDirectConnected)
            XCTAssertEqual(pair.hostLink.fusionWebPreference, true)
            XCTAssertEqual(pair.guestLink.fusionWebPreference, true)

            try fixture.mark("part1-web-only")
            try await movePoint6PairToWeb(pair)
            let relayDeliveries = pair.guestLink.webDeliveryCount
            try await sharePoint6Chat(pair)
            try await openPoint6Chat(pair)
            XCTAssertGreaterThan(pair.guestLink.webDeliveryCount, relayDeliveries)
            XCTAssertFalse(pair.hostLink.isDirectConnected)
            XCTAssertFalse(pair.guestLink.isDirectConnected)
            XCTAssertFalse(try fixture.requests(in: "part1-web-only").contains {
                $0.action == "prepare" || $0.action == "approve"
            })
        }
    }

    func testPoint6SettingsReplySurvivesDirectToWebAndBack() async throws {
        try await withPoint6SettingsPair(phase: "part2-pair") { fixture, pair in
            try fixture.mark("part2-direct-first")
            try await sharePoint6Chat(pair)
            try await openPoint6Chat(pair)
            let client = pair.guestClient
            let prompt = "Continue through a change of route"
            let chunks = point6ReplyChunks()
            let runID = try await sendPoint6Prompt(prompt, through: pair)

            let directDeliveries = pair.guestLink.directDeliveryCount
            try await emitPoint6Chunk(chunks[0], expected: chunks[0], runID: runID, through: pair)
            XCTAssertGreaterThan(pair.guestLink.directDeliveryCount, directDeliveries)

            try fixture.mark("part2-web-middle")
            try await movePoint6PairToWeb(pair)
            let webDeliveries = pair.guestLink.webDeliveryCount
            try await emitPoint6Chunk(chunks[1], expected: chunks[0] + chunks[1], runID: runID, through: pair)
            XCTAssertGreaterThan(pair.guestLink.webDeliveryCount, webDeliveries)
            XCTAssertFalse(pair.hostLink.isDirectConnected)
            XCTAssertFalse(pair.guestLink.isDirectConnected)

            try fixture.mark("part2-direct-return")
            pair.direct.available = true
            try await waitForPoint6("The same Macs should restore their Direct route") {
                pair.hostLink.isDirectConnected && pair.guestLink.isDirectConnected && client.connection == .online
            }
            let resumedDirectDeliveries = pair.guestLink.directDeliveryCount
            let fullReply = chunks.joined()
            try await emitPoint6Chunk(chunks[2], expected: fullReply, runID: runID, through: pair)
            XCTAssertGreaterThan(pair.guestLink.directDeliveryCount, resumedDirectDeliveries)
            try await finishPoint6Reply(fullReply, prompt: prompt, through: pair)
            try await verifyPoint6SavedReply(fullReply, prompt: prompt, through: pair)
            XCTAssertTrue(pair.guestSettings.client === client)
            XCTAssertEqual(client.selectedThread, pair.threadID)
        }
    }

    func testPoint6SignedOutMacOffersReconnectWhenBothCarriersAreGone() async throws {
        try await withPoint6SettingsPair(phase: "part2-reconnect-pair") { _, pair in
            try await movePoint6PairToWeb(pair)
            pair.direct.available = true
            try await waitForPoint6("Both Macs should restore their Direct route") {
                pair.hostLink.isDirectConnected && pair.guestLink.isDirectConnected
            }
            let firstPair = try XCTUnwrap(pair.guestSettings.firstPair)
            pair.guestSettings.bind(.init(profile: pair.guestProfile, credential: nil))
            XCTAssertTrue(pair.guestLink.isDirectConnected)
            XCTAssertTrue(pair.guestSettings.localWebStatus.hasPrefix("Away from home: off."))
            pair.hostLink.disconnectDirect()
            try await waitForPoint6("The signed-out Mac should offer reconnect to the saved Mac") {
                !pair.guestLink.isDirectConnected && firstPair.workspaceConnection == .offline
            }
            XCTAssertTrue(pair.guestSettings.isPaired)
        }
    }

    func testPoint9QuietRelayTrafficForLinkedSettingsPairs() async throws {
        guard let count = ProcessInfo.processInfo.environment["FUSION_LINKED_TRAFFIC_PAIRS"].flatMap(Int.init),
              count == 1 || count == 3 else { throw XCTSkip("Requires a sealed quiet-traffic loopback run.") }
        let prefix = count == 1 ? "one" : "three"

        func withPairs(_ pairs: [Point6SettingsPair]) async throws {
            guard pairs.count == count else {
                try await withPoint6SettingsPair(phase: "quiet-setup-\(pairs.count)", pairIndex: pairs.count) { _, next in
                    try await withPairs(pairs + [next])
                }
                return
            }

            let fixture = try await NativeMacPoint6LoopbackFixture.load()
            for pair in pairs {
                try await movePoint6PairToWeb(pair)
                try await sharePoint6Chat(pair)
            }
            func allSettled() -> Bool {
                pairs.allSatisfy { pair in
                    pair.guestClient.connection == .online && !pair.guestClient.isRefreshingModels &&
                        !pair.hostLink.hasStagedMessage && !pair.guestLink.hasStagedMessage &&
                        !pair.hostLink.isDirectConnected && !pair.guestLink.isDirectConnected
                }
            }

            func staysOnline() -> Bool {
                pairs.allSatisfy { pair in
                    pair.hostLink.canCarryApplication && pair.guestLink.canCarryApplication &&
                        pair.guestClient.connection == .online &&
                        !pair.hostLink.isDirectConnected && !pair.guestLink.isDirectConnected
                }
            }
            try await Task.sleep(for: .seconds(3))
            try await waitForPoint6("All linked catalogs should finish loading", until: allSettled)
            XCTAssertTrue(pairs.allSatisfy { $0.guestClient.selectedThread == nil })
            try await fixture.recordQuietMinute(prefix + "-list", staysOnline: staysOnline)

            for pair in pairs { try await openPoint6Chat(pair) }
            try await Task.sleep(for: .seconds(3))
            try await waitForPoint6("All selected histories should finish loading", until: allSettled)
            try await fixture.recordQuietMinute(prefix + "-chat", staysOnline: staysOnline)

            // The same owners remain active with no view observing the clients.
            // This models a hidden presentation without constructing a window.
            try await waitForPoint6("The detached owners should keep their selections and carriers") {
                allSettled() && pairs.allSatisfy { $0.guestClient.selectedThread == $0.threadID }
            }
            try await fixture.recordQuietMinute(prefix + "-hidden", staysOnline: staysOnline)
            XCTAssertTrue(pairs.allSatisfy { $0.guestClient.selectedThread == $0.threadID })
            try await Task.sleep(for: .seconds(16))
        }

        try await withPairs([])
    }

    func testPoint6EnrollmentHonorsTheRelayRateLimit() async throws {
        let phase = "part4-registration-limit"
        try await withPoint6SettingsPair(phase: phase, enroll: false, saturateRegistration: true) { fixture, pair in
            try await waitForPoint6("Both installations should see the same account registration limit") {
                let refused = (try? fixture.requests(in: phase))?.filter { $0.action == "prepare" && $0.status == 429 } ?? []
                return Set(refused.compactMap(\.side)) == ["host", "guest"]
            }
            try await Task.sleep(for: .seconds(2))
            let refused = try fixture.requests(in: phase).filter { $0.action == "prepare" && $0.status == 429 }
            XCTAssertEqual(refused.count, 2, "Neither Mac should retry immediately after a 429")
            XCTAssertTrue(pair.hostLink.isDirectConnected && pair.guestLink.isDirectConnected)
        }
    }

    func testPoint6WebRequestCountsForListOpenAndSixHundredWords() async throws {
        try await withPoint6SettingsPair(phase: "part4-pair") { fixture, pair in
            try await sharePoint6Chat(pair)
            try fixture.mark("part4-web-ready")
            try await movePoint6PairToWeb(pair)
            let client = pair.guestClient

            let list = "part4-list"
            try fixture.mark(list)
            try await client.reconnected()
            try await waitForPoint6("The chat list should finish loading over Fusion Web") {
                client.connection == .online && !client.isRefreshingModels &&
                    client.chats.contains { $0.threadID == pair.threadID } &&
                    !pair.hostLink.hasStagedMessage && !pair.guestLink.hasStagedMessage
            }

            let open = "part4-open"
            try fixture.mark(open)
            try await openPoint6Chat(pair)

            let reply = "part4-reply-600"
            try fixture.mark(reply)
            let prompt = "Give the sample reply"
            let runID = try await sendPoint6Prompt(prompt, through: pair)
            let chunks = point6ReplyChunks()
            var text = ""
            for chunk in chunks {
                text += chunk
                try await emitPoint6Chunk(chunk, expected: text, runID: runID, through: pair)
            }
            XCTAssertEqual(text.split(separator: " ").count, 600)
            try await finishPoint6Reply(text, prompt: prompt, through: pair)
            XCTAssertFalse(pair.hostLink.isDirectConnected)
            XCTAssertFalse(pair.guestLink.isDirectConnected)
            try fixture.mark("part4-end")

            for phase in [list, open, reply] {
                let requests = try fixture.requests(in: phase).filter { $0.reachedRelay == true }
                let sends = requests.filter { $0.action == "send" && $0.frameType == "data" }
                let receipts = Set(sends.compactMap(\.receipt))
                let counts = Dictionary(grouping: requests.compactMap(\.action), by: { $0 })
                    .map { "\($0.key)=\($0.value.count)" }.sorted().joined(separator: " ")
                print("Point 6 \(phase) completed requests \(counts), unique data receipts=\(receipts.count)")
                XCTAssertEqual(Set(sends.compactMap(\.side)), ["host", "guest"], phase)
                XCTAssertFalse(receipts.isEmpty, phase)
                XCTAssertFalse(requests.contains { $0.status == 429 }, phase)
            }
            try await verifyPoint6SavedReply(text, prompt: prompt, through: pair)
        }
    }

    func testPoint6UnpairBeforeWebEnrollmentDoesNotBlockTheNextPair() async throws {
        let phase = "part3-before-enrollment"
        try await withPoint6SettingsPair(phase: phase, enroll: false) { fixture, pair in
            try await waitForPoint6("The first prepare cannot reach rc.21") {
                (try? fixture.requests(in: phase).contains {
                    $0.action == "prepare" && $0.side == "host" && $0.reachedRelay == false
                }) == true
            }
            pair.hostSettings.unpair(try XCTUnwrap(pair.hostSettings.unpairTarget))
            XCTAssertNil(pair.hostSettings.client)
            try fixture.mark(phase)
            try await waitForPoint6("rc.21 should confirm this installation was never enrolled") {
                (try? fixture.requests(in: phase).contains {
                    $0.action == "revoke" && $0.side == "host" && $0.reachedRelay == true && $0.status == 404
                }) == true
            }
            let firstPair = try XCTUnwrap(pair.hostSettings.firstPair)
            for _ in 0..<10 {
                do {
                    _ = try await firstPair.create(over: pair.loopback)
                    return
                } catch NativeMacPeerRecoveryFailure.unavailable {
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            XCTFail("A never-enrolled Web reservation must not block a new pairing code")
        }
    }

    func testPoint6PauseReachesTheOfflinePeerOnReturn() async throws {
        try await checkPoint6OfflineWithdrawal(.pause)
    }

    func testPoint6WebOffReachesTheOfflinePeerOnReturn() async throws {
        try await checkPoint6OfflineWithdrawal(.off)
    }

    func testPoint6UnpairReachesTheOfflinePeerOnReturn() async throws {
        try await checkPoint6OfflineWithdrawal(.unpair)
    }

    private func checkPoint6OfflineWithdrawal(_ change: SharingChange) async throws {
        let phase = "part3-\(change)"
        try await withPoint6SettingsPair(phase: "\(phase)-pair") { fixture, pair in
            try await movePoint6PairToWeb(pair)
            try await sharePoint6Chat(pair)
            try await openPoint6Chat(pair)
            let linkID = try XCTUnwrap(pair.hostLink.linkedID)
            let relay = try XCTUnwrap(fixture.guest.access.eligibleRelay)
            let ownerStartsOffline = change == .off || change == .unpair
            let offline = "\(phase)-other-offline"
            try fixture.mark(offline, offline: ownerStartsOffline ? ["host", "guest"] : ["guest"])
            switch change {
            case .pause:
                pair.hostSettings.setLocalSharingPaused(true)
                XCTAssertTrue(pair.hostSettings.localSharingPaused)
                XCTAssertNil(pair.hostSettings.client)
            case .off:
                pair.hostSettings.setFusionWeb(false)
                XCTAssertFalse(pair.hostSettings.usesFusionWeb)
                XCTAssertFalse(pair.hostLink.canCarryApplication)
            case .unpair:
                pair.hostSettings.unpair(try XCTUnwrap(pair.hostSettings.unpairTarget))
                XCTAssertNil(pair.hostSettings.client)
            case .unshare:
                XCTFail("This proof covers linked Mac Settings")
            }
            let action = change == .unpair ? "revoke" : "set_pause"
            var reopenedHost: NativeMacLinkedDevices?
            defer { reopenedHost?.finish() }
            if ownerStartsOffline {
                try await waitForPoint6("The choice must be saved while this Mac cannot reach the relay") {
                    let saved = change == .unpair ? !pair.hostSettings.isPaired
                        : pair.hostSettings.fusionWebOffNotice == "Fusion Web is off on this Mac. Waiting for the server to confirm."
                    return saved && (try? fixture.requests(in: offline).contains {
                        $0.side == "host" && $0.reachedRelay == false &&
                            (change == .unpair ? $0.action == action : $0.action == "status")
                    }) == true
                }
                if change == .unpair {
                    pair.hostSettings.finish()
                    try fixture.mark(offline, offline: ["guest"])
                    reopenedHost = try pair.reopenHost()
                    XCTAssertFalse(try XCTUnwrap(reopenedHost).isPaired)
                } else {
                    try fixture.mark(offline, offline: ["guest"])
                }
            }
            try await waitForPoint6("The withdrawing Mac should tell rc.21 while the other Mac is offline") {
                (try? fixture.requests(in: offline).contains {
                    $0.side == "host" && $0.action == action && $0.reachedRelay == true &&
                        (200...299).contains($0.status ?? 0)
                }) == true
            }
            try fixture.mark("\(phase)-other-returns")
            if change == .unpair {
                do {
                    _ = try await relay.pauseStatus(linkID: linkID)
                    XCTFail("The returning Mac must see that the pair was removed")
                } catch let error as NativeDeviceLinkRelayError {
                    guard case .http(410, _) = error else { throw error }
                }
                try await waitForPoint6("The returning Settings must remove the revoked pair") {
                    !pair.guestSettings.isPaired && pair.guestSettings.client == nil
                }
            } else {
                let status = try await relay.pauseStatus(linkID: linkID)
                guard case .active(let view) = status else {
                    return XCTFail("The returning Mac should see the saved pause")
                }
                XCTAssertTrue(view.peer.paused)
                try await waitForPoint6("The returning Mac should stop showing the peer online") {
                    pair.guestSettings.statusText == "Offline" && !pair.guestLink.canCarryApplication
                }
            }
        }
    }

    private func movePoint6PairToWeb(_ pair: Point6SettingsPair) async throws {
        pair.direct.available = false
        try XCTUnwrap(pair.hostSettings.firstPair).homeNetworkUnavailable()
        try XCTUnwrap(pair.guestSettings.firstPair).homeNetworkUnavailable()
        try await waitForPoint6("The same pair should still have a usable Fusion Web route") {
            !pair.hostLink.isDirectConnected && !pair.guestLink.isDirectConnected &&
                pair.hostLink.canCarryApplication && pair.guestLink.canCarryApplication &&
                pair.guestClient.connection == .online
        }
    }

    private func sharePoint6Chat(_ pair: Point6SettingsPair) async throws {
        await pair.hostSettings.refreshLocalProjects()
        pair.hostSettings.setShared(true, projectID: try XCTUnwrap(UUID(uuidString: pair.host.projectID)))
        try await waitForPoint6("The guest should see the host's saved chat") {
            pair.guestClient.projects.count == 1 && pair.guestClient.chats.contains { $0.threadID == pair.threadID }
        }
    }

    private func openPoint6Chat(_ pair: Point6SettingsPair) async throws {
        try await pair.guestClient.open(pair.threadID)
        try await waitForPoint6("The guest should open the saved chat and see the original history") {
            pair.guestClient.history.compactMap(\.text) == ["Original question", "Original reply"] &&
                !pair.hostLink.hasStagedMessage && !pair.guestLink.hasStagedMessage
        }
    }

    private func sendPoint6Prompt(_ prompt: String, through pair: Point6SettingsPair) async throws -> String {
        try await pair.guestClient.send(prompt, to: pair.threadID)
        try await waitForPoint6("The saved chat should accept one Send") {
            pair.guestClient.activeRun?.started == true || pair.guestClient.activeRun?.error != nil
        }
        let run = try XCTUnwrap(pair.guestClient.activeRun)
        XCTAssertTrue(run.started)
        XCTAssertNil(run.error)
        XCTAssertEqual(run.threadID, pair.threadID)
        return run.id
    }

    private func point6ReplyChunks() -> [String] {
        [0..<200, 200..<400, 400..<600].map { range in
            (range.lowerBound == 0 ? "" : " ") + range.map { "word\($0)" }.joined(separator: " ")
        }
    }

    private func emitPoint6Chunk(_ chunk: String, expected: String, runID: String,
                                 through pair: Point6SettingsPair) async throws {
        try await pair.host.runtime.injectReply(.delta(chunk))
        do {
            try await waitForPoint6("The guest should receive the next part of this same reply exactly once") {
                pair.guestClient.activeRun?.reply == expected && pair.guestClient.activeRun?.id == runID &&
                    !pair.hostLink.hasStagedMessage && !pair.guestLink.hasStagedMessage
            }
        } catch {
            let actual = pair.guestClient.activeRun?.reply ?? ""
            print("Point 6 reply expected \(expected.utf8.count) bytes, saw \(actual.utf8.count); " +
                  "host staged=\(pair.hostLink.hasStagedMessage), guest staged=\(pair.guestLink.hasStagedMessage)")
            throw error
        }
    }

    private func finishPoint6Reply(_ text: String, prompt: String, through pair: Point6SettingsPair) async throws {
        try await pair.host.runtime.injectReply(.completed(text: text, finishReason: "stop", usage: nil))
        let expected = ["Original question", "Original reply", prompt, text]
        try await waitForPoint6("Both Macs should see the live reply finish") {
            !pair.host.library.hasRunningResponse(threadID: pair.thread) &&
                pair.guestClient.activeRun?.finish == .complete && pair.guestClient.activeRun?.reply == text &&
                !pair.hostLink.hasStagedMessage && !pair.guestLink.hasStagedMessage
        }
        XCTAssertEqual(pair.host.library.thread(id: pair.thread)?.messages.map(\.content), expected)
        let requests = await pair.host.runtime.requests
        XCTAssertEqual(requests.count, 1)
    }

    private func verifyPoint6SavedReply(_ text: String, prompt: String, through pair: Point6SettingsPair) async throws {
        let client = pair.guestClient
        try await client.open(pair.threadID)
        try await waitForPoint6("The new history page should finish loading") { !client.isLoadingHistory }
        for _ in 0..<8 {
            guard client.olderHistory != nil else { break }
            try await client.readOlder()
            try await waitForPoint6("The earlier history page should finish loading") { !client.isLoadingHistory }
        }
        XCTAssertNil(client.olderHistory)
        try await waitForPoint6("The saved history should contain the prompt and reply once") {
            pair.guestClient.history.compactMap(\.text) == ["Original question", "Original reply", prompt, text] &&
                !pair.hostLink.hasStagedMessage && !pair.guestLink.hasStagedMessage
        }
    }

    private final class Point6DirectAvailability {
        var available = true
    }

    private struct Point6SettingsPair {
        let host: NamedChats
        let hostSettings: NativeMacLinkedDevices
        let guestSettings: NativeMacLinkedDevices
        let hostLink: NativeMacPeerLink
        let guestLink: NativeMacPeerLink
        let guestClient: NativeMacLinkedChatClient
        let thread: UUID
        let direct: Point6DirectAvailability
        let guestProfile: LocalProfileID
        let loopback: NativeMacPeerDirectTransport
        let reopenHost: @MainActor () throws -> NativeMacLinkedDevices

        var threadID: String { thread.uuidString.lowercased() }
    }

    private func withPoint6SettingsPair(phase: String, enroll: Bool = true, saturateRegistration: Bool = false,
        pairIndex: Int = 0,
        _ check: (NativeMacPoint6LoopbackFixture, Point6SettingsPair) async throws -> Void) async throws {
        let fixture = try await NativeMacPoint6LoopbackFixture.load(pairIndex: pairIndex)
        if saturateRegistration {
            try fixture.mark("part4-registration-quota-setup")
            let web = try XCTUnwrap(fixture.host.access.eligibleRelay)
            let linkID = try NativeDeviceLinkCrypto.base64url(NativeDeviceLinkCrypto.randomBytes(count: 24))
            let ticket = try NativeDeviceLinkCrypto.base64url(NativeDeviceLinkCrypto.randomBytes(count: 32))
            for _ in 0..<24 {
                _ = try await web.prepare(linkID: linkID, role: .host, ticket: ticket)
            }
        }
        try fixture.mark(phase)
        let models = try await makeNamedChatModels([.init(id: "synthetic-phone", displayName: "Synthetic model")])
        let host = try await makeNamedChats(models: models, bindsModels: false)
        let guest = try await makeNamedChats(bindsModels: false)
        let thread = try await host.makeListedChat(project: host.reference)
        try models.models.initializeLibrary(host.library)
        let key = NativeChatModelSelectionKey(ownerID: host.owner, threadID: thread.id)
        try models.models.selectProvider(.llamacpp, for: key)
        try models.models.selectModel("synthetic-phone", local: models.local, chat: key)
        let seed = NativeChatRunOwner(paneID: UUID(), threadID: thread.id, selectionGeneration: 1,
            requestID: UUID().uuidString)
        try host.library.reserveRun(seed)
        do {
            defer { host.library.releaseRun(seed) }
            _ = try await host.library.beginExecution(prompt: "Original question", userMessageID: UUID(),
                assistantMessageID: UUID(), provider: .developerDefault, owner: seed)
            _ = try await host.library.completeExecution(text: "Original reply", finishReason: "stop",
                usage: nil, owner: seed)
        }

        struct ProtectedStores {
            let installation = UUID()
            let profile = ProtectedWitnessFixtureKey()
            let witness = ProtectedWitnessFixtureKey()
            let preferences = ProtectedWitnessFixtureKey()
            let application = ProtectedWitnessFixtureKey()
        }

        func settings(_ local: NamedChats, account: NativeMacPoint6LoopbackFixture.Account, name: String,
                      stores: ProtectedStores) throws -> NativeMacLinkedDevices {
            let pair = NativeMacPeerFirstPair(recovery: .init(installation: stores.installation,
                profile: stores.profile, witness: stores.witness))
            try pair.readSavedPair()
            let storage = NativeMacPeerSettingsStorage(pair: pair, preferences: stores.preferences,
                applicationStorage: { _ in stores.application })
            let devices = NativeMacLinkedDevices(openLocalSettings: { _, _ in storage },
                makeWorkspaceNames: { NativeDeviceLinkNames(readComputerName: { name }) })
            let scope = NativeMacLinkedDevices.Scope(profile: local.owner, credential: account.credential)
            devices.bind(scope)
            devices.bindLocalProjectSource { profile in
                try await NativeSettingsWorkspaceRouter.phoneProjects(profileID: profile, projectServices: local.services)
            }
            devices.bindLocalCatalog { owner, current, shares in
                NativeMacWorkspaceCatalog(owner: owner, router: local.router, projects: local.services,
                    library: local.library, isCurrent: current, sharedProjectIDs: shares,
                    remoteRuns: .init(models: { models.catalog(owner) }, start: { link, request, isCurrent in
                        try await local.routeRun(link, request, isCurrent, { local.library.state == .ready })
                    }))
            }
            XCTAssertFalse(devices.isEnabled)
            devices.setEnabled(true)
            devices.updateLocalWebAuthority(account.access, generation: UUID(), for: scope)
            return devices
        }

        let hostStores = ProtectedStores()
        let reopenHost = { try settings(host, account: fixture.host, name: "Host Mac", stores: hostStores) }
        let left = try reopenHost()
        let right = try settings(guest, account: fixture.guest, name: "Guest Mac", stores: .init())
        defer { left.finish(); right.finish() }
        let hostPair = try XCTUnwrap(left.firstPair), guestPair = try XCTUnwrap(right.firstPair)
        let direct = Point6DirectAvailability()
        var offers: [NativeMacPeerNearbyDiscovery.Match] = []
        let loopback = NativeMacPeerDirectTransport.loopbackFirstPair(offers: { offers }, publish: { offers.append($0) },
            directAvailable: { direct.available })
        let code = try await hostPair.create(over: loopback)
        try await guestPair.join(code: code, over: loopback)
        try await waitForPoint6("Pairing words should appear on both Macs") {
            !hostPair.words.isEmpty && !guestPair.words.isEmpty
        }
        XCTAssertEqual(hostPair.words, guestPair.words)
        XCTAssertEqual(hostPair.pairingScope, .homeAndWeb)
        XCTAssertEqual(guestPair.pairingScope, .homeAndWeb)
        let disclosure = "Approving links these Macs on your home network and through Fusion Web."
        XCTAssertEqual(hostPair.comparisonDisclosure, disclosure)
        XCTAssertEqual(guestPair.comparisonDisclosure, disclosure)
        try await hostPair.approve()
        XCTAssertNil(left.client, "The other Mac has not approved")
        XCTAssertNil(right.client, "The other Mac has not approved")
        XCTAssertFalse(try fixture.requests(in: phase).contains { $0.action == "prepare" || $0.action == "approve" })
        if !enroll, !saturateRegistration { try fixture.mark(phase, offline: ["host", "guest"]) }
        try await guestPair.approve()
        try await waitForPoint6("The same words should authorize Direct and register Fusion Web automatically") {
            left.client?.connection == .online && right.client?.connection == .online &&
                left.nearbyWorkspaceLink?.isDirectConnected == true && right.nearbyWorkspaceLink?.isDirectConnected == true &&
                (!enroll || hostPair.webState == .active && guestPair.webState == .active)
        }
        try await check(fixture, Point6SettingsPair(host: host, hostSettings: left, guestSettings: right,
            hostLink: try XCTUnwrap(left.nearbyWorkspaceLink), guestLink: try XCTUnwrap(right.nearbyWorkspaceLink),
            guestClient: try XCTUnwrap(right.client), thread: thread.id, direct: direct, guestProfile: guest.owner,
            loopback: loopback, reopenHost: reopenHost))
    }

    private func waitForPoint6(_ failure: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail(failure)
                throw NativeRuntimeError.timedOut
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func checkLinkedMacSettings(send: Bool, stop: Bool = false, review: Bool = false,
                                        create: Bool = false, withoutProject: Bool = false,
                                        revoke: SharingChange? = nil, commandReview: Bool = false) async throws {
        let model = send ? try await makeNamedChatModels([.init(id: "synthetic-phone", displayName: "Synthetic model")],
            memoryOnly: commandReview) : nil
        let north = try await makeNamedChats(models: model, bindsModels: false, allowsProjectless: withoutProject)
        let south = try await makeNamedChats(bindsModels: false)
        func saveChat(_ fixture: NamedChats, project: NativeChatProjectReference?, label: String) async throws -> UUID {
            let thread = try await fixture.makeListedChat(project: project)
            let run = NativeChatRunOwner(paneID: UUID(), threadID: thread.id, selectionGeneration: 1,
                requestID: UUID().uuidString)
            try fixture.library.reserveRun(run)
            defer { fixture.library.releaseRun(run) }
            _ = try await fixture.library.beginExecution(prompt: "Question from " + label, userMessageID: UUID(),
                assistantMessageID: UUID(), provider: .developerDefault, owner: run)
            _ = try await fixture.library.completeExecution(text: "Answer from " + label,
                finishReason: "stop", usage: nil, owner: run)
            return thread.id
        }

        let northThread = try await saveChat(north, project: north.reference, label: "North")
        let southThread = try await saveChat(south, project: south.reference, label: "South")
        let northUnfiled = try await saveChat(north, project: nil, label: "Unfiled")
        let unfiledID = northUnfiled.uuidString.lowercased()
        if let model {
            try model.models.initializeLibrary(north.library)
            let key = NativeChatModelSelectionKey(ownerID: north.owner, threadID: northThread)
            try model.models.selectProvider(.llamacpp, for: key)
            try model.models.selectModel("synthetic-phone", local: model.local, chat: key)
        }
        func workspace(_ fixture: NamedChats, name: String) -> NativeMacLinkedDevices {
            let pair = NativeMacPeerFirstPair(recovery: .init(installation: UUID(),
                profile: ProtectedWitnessFixtureKey(), witness: ProtectedWitnessFixtureKey()))
            let settings = NativeMacPeerSettingsStorage(pair: pair, preferences: ProtectedWitnessFixtureKey(),
                applicationStorage: { _ in ProtectedWitnessFixtureKey() })
            let links = NativeMacLinkedDevices(openLocalSettings: { _, _ in settings },
                makeWorkspaceNames: { NativeDeviceLinkNames(readComputerName: { name }) })
            links.bind(.init(profile: fixture.owner, credential: nil))
            links.bindLocalProjectSource { profile in
                try await NativeSettingsWorkspaceRouter.phoneProjects(profileID: profile, projectServices: fixture.services)
            }
            links.bindLocalCatalog { owner, current, shares in
                NativeMacWorkspaceCatalog(owner: owner, router: fixture.router, projects: fixture.services,
                    library: fixture.library, isCurrent: current, sharedProjectIDs: shares,
                    remoteRuns: send ? .init(models: { model?.catalog(owner) ?? .empty }, start: { host, request, current in
                        try await fixture.routeRun(host, request, current, { fixture.library.state == .ready })
                    }) : nil)
            }
            return links
        }

        let left = workspace(north, name: "North Mac"), right = workspace(south, name: "South Mac")
        defer { left.finish(); right.finish() }
        XCTAssertNil(left.client)
        XCTAssertFalse(left.isEnabled)
        left.setEnabled(true)
        right.setEnabled(true)
        let host = try XCTUnwrap(left.firstPair), guest = try XCTUnwrap(right.firstPair)
        var offers: [NativeMacPeerNearbyDiscovery.Match] = []
        let loopback = NativeMacPeerDirectTransport.loopbackFirstPair(offers: { offers }, publish: { offers.append($0) })
        let code = try await host.create(over: loopback)
        try await guest.join(code: code, over: loopback)
        func wait(_ condition: () -> Bool, _ failure: String) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while !condition() {
                guard ContinuousClock.now < deadline else {
                    XCTFail(failure)
                    throw NativeRuntimeError.timedOut
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await wait({ !host.words.isEmpty && !guest.words.isEmpty }, "Pairing words should appear")
        XCTAssertEqual(host.words, guest.words)
        try await host.approve()
        XCTAssertNil(left.client, "The other Mac has not approved")
        try await guest.approve()
        try await wait({ left.client?.connection == .online && right.client?.connection == .online }, "Both catalogs should connect")
        let northClient = try XCTUnwrap(left.client), southClient = try XCTUnwrap(right.client)
        if create, !southClient.actions.contains(.newChat) {
            return XCTFail("The paired Settings client cannot create a new shared chat.")
        }
        if send {
            guard southClient.allowsRemoteWrites else {
                return XCTFail("The paired Settings client does not offer Send into existing chats.")
            }
            XCTAssertTrue(north.library.canStartRun(threadID: northThread), "The saved fixture has no producer")
        }
        XCTAssertTrue(northClient.projects.isEmpty)
        XCTAssertTrue(southClient.projects.isEmpty)
        await left.refreshLocalProjects()
        await right.refreshLocalProjects()
        left.setShared(true, projectID: try XCTUnwrap(UUID(uuidString: north.projectID)))
        right.setShared(true, projectID: try XCTUnwrap(UUID(uuidString: south.projectID)))
        let northID = northThread.uuidString.lowercased(), southID = southThread.uuidString.lowercased()
        try await wait({
            southClient.chats.contains { $0.threadID == northID } &&
                northClient.chats.contains { $0.threadID == southID }
        }, "Each Mac should see the other Mac's shared chat")
        XCTAssertEqual(northClient.projects.count, 1)
        XCTAssertEqual(southClient.projects.count, 1)
        XCTAssertEqual(Set(southClient.chats.map(\.threadID)), [northID, unfiledID])
        XCTAssertEqual(northClient.chats.map(\.threadID), [southID])
        XCTAssertEqual(northClient.computerName, "South Mac")
        XCTAssertEqual(southClient.computerName, "North Mac")
        try await southClient.open(northID)
        try await northClient.open(southID)
        try await wait({
            southClient.history.count == 2 && northClient.history.count == 2
        }, "Both chats should load their real disk-backed history")
        XCTAssertEqual(southClient.history.compactMap(\.text), ["Question from North", "Answer from North"])
        XCTAssertEqual(northClient.history.compactMap(\.text), ["Question from South", "Answer from South"])

        if send {
            let prompt = "Continue this saved chat"
            if create {
                let projectID: String?
                if withoutProject {
                    try await wait({ southClient.canStartProjectlessChat }, "The host must offer new chats without a project")
                    projectID = nil
                } else {
                    projectID = try XCTUnwrap(southClient.projects.first?.projectID)
                }
                try await southClient.startNewChat(projectID: projectID, prompt: prompt)
            } else {
                try await southClient.send(prompt, to: northID)
            }
            try await wait({
                southClient.activeRun?.started == true || southClient.activeRun?.error != nil
            }, "The paired Mac should answer the Send request")
            guard southClient.activeRun?.started == true else {
                return XCTFail("Send was refused: \(String(describing: southClient.activeRun?.error))")
            }
            if !create { XCTAssertEqual(southClient.activeRun?.threadID, northID) }
            if let revoke {
                let binding = try await north.binding(0)
                let project = try XCTUnwrap(southClient.projects.first?.projectID)
                let edit: Task<NativeWorkspaceToolResult, Never>?
                let reviewOwner: NativeAgentWorkspaceAccessStore?
                let nativeReviewID: UUID?
                let peerReviewID: String?
                if revoke == .unshare {
                    edit = Task { @MainActor in await binding.create("local-decision.txt") }
                    try await wait({ southClient.activeRun?.approval != nil }, "Both Macs should see the same pending review")
                    reviewOwner = try XCTUnwrap(north.workspaces.list.first?.linkedPhoneReviewOwner)
                    nativeReviewID = try XCTUnwrap(reviewOwner?.pendingReview?.id)
                    peerReviewID = try XCTUnwrap(southClient.activeRun?.approval?.id)
                } else {
                    edit = nil
                    reviewOwner = nil
                    nativeReviewID = nil
                    peerReviewID = nil
                }
                switch revoke {
                case .pause: left.setLocalSharingPaused(true)
                case .off: left.setEnabled(false)
                case .unpair: left.unpair(try XCTUnwrap(left.unpairTarget))
                case .unshare: left.setShared(false, projectID: try XCTUnwrap(UUID(uuidString: north.projectID)))
                }
                try await wait({
                    southClient.connection == .offline || southClient.connection == .revoked ||
                        !southClient.projects.contains { $0.projectID == project }
                }, "The other Mac should lose control of the withdrawn chat")
                do {
                    try await southClient.send("A late message", to: northID)
                    XCTFail("Send must refuse after sharing is withdrawn")
                } catch NativeMacLinkedChatClient.Failure.unavailable {}
                  catch NativeMacLinkedChatClient.Failure.chatUnavailable {}
                  catch NativeMacLinkedChatClient.Failure.runInProgress {}
                do {
                    try await southClient.startNewChat(projectID: project, prompt: "A late new chat")
                    XCTFail("New Chat must refuse after sharing is withdrawn")
                } catch NativeMacLinkedChatClient.Failure.unavailable {}
                  catch NativeMacLinkedChatClient.Failure.chatUnavailable {}
                  catch NativeMacLinkedChatClient.Failure.runInProgress {}
                XCTAssertFalse(southClient.canStop, "The other Mac cannot stop a detached host reply")
                XCTAssertNotNil(southClient.sharingRefusal, "The linked Mac explains the refusal")
                do {
                    try await southClient.stop()
                    XCTFail("Stop must refuse after sharing is withdrawn")
                } catch NativeMacLinkedChatClient.Failure.unavailable {}
                XCTAssertFalse(southClient.canDecide(approvalID: peerReviewID))
                if let peerReviewID, let reviewOwner, let nativeReviewID, let edit {
                    do {
                        try await southClient.decide(allow: true, approvalID: peerReviewID)
                        XCTFail("A late remote approval must refuse after sharing is withdrawn")
                    } catch NativeMacLinkedChatClient.Failure.approvalUnavailable {}
                      catch NativeMacLinkedChatClient.Failure.unavailable {}
                    XCTAssertEqual(reviewOwner.pendingReview?.id, nativeReviewID,
                                   "The host keeps the exact pending review")
                    XCTAssertFalse(north.fileExists("local-decision.txt"))
                    reviewOwner.resolveReview(id: nativeReviewID, approved: true)
                    let accepted = await edit.value
                    XCTAssertTrue(accepted.success, accepted.output)
                    XCTAssertTrue(north.fileExists("local-decision.txt"))
                    XCTAssertNil(reviewOwner.pendingReview)
                }
                await north.runtime.releaseReply()
                try await wait({ !north.library.hasRunningResponse(threadID: northThread) },
                    "The local host reply should settle")
                XCTAssertEqual(north.library.thread(id: northThread)?.messages.last?.content,
                               LinkedPhoneWorkspaceRuntime.answer, "The running local reply must finish normally")
                let requests = await north.runtime.requests
                XCTAssertEqual(requests.count, 1, "No later request was run")
                return
            }
            if stop {
                _ = try await north.binding(0)
                guard southClient.canStop else { return XCTFail("The paired Settings client cannot stop its running reply.") }
                try await southClient.stop()
                try await wait({ southClient.activeRun?.finish == .stopped }, "The running reply should stop")
                try await wait({ !north.library.hasRunningResponse(threadID: northThread) }, "The host should settle Stop")
                XCTAssertEqual(north.library.thread(id: northThread)?.messages.filter { $0.content == prompt }.count, 1)
            } else {
                if commandReview {
                    try await checkLinkedCommand(on: north, from: southClient)
                }
                if review {
                    let binding = try await north.binding(0)
                    let oldNotes = north.folder.appendingPathComponent("old-notes.md")
                    try Data("Synthetic notes".utf8).write(to: oldNotes)
                    XCTAssertTrue(binding.configuration.tools.contains("trashPath"),
                        "A linked Mac in Ask mode should offer the same reviewed delete as a local chat")
                    guard binding.configuration.tools.contains("trashPath") else { return }
                    let trash = Task { @MainActor in
                        await binding.handler(.init(callID: UUID().uuidString.lowercased(),
                            grantID: binding.configuration.grantId, toolName: "trashPath",
                            arguments: .init(path: "old-notes.md")), .unmanaged)
                    }
                    try await wait({
                        southClient.activeRun?.approval?.summary.contains("old-notes.md") == true
                    }, "The linked Mac should see the delete review")
                    let local = try XCTUnwrap(north.workspaces.list.first?.linkedPhoneReviewOwner)
                    let delete = try XCTUnwrap(local.pendingReview)
                    XCTAssertEqual(delete.path, "old-notes.md")
                    XCTAssertTrue(north.fileExists("old-notes.md"), "No deletion before the first answer")
                    let remoteDelete = try XCTUnwrap(southClient.activeRun?.approval)
                    try await southClient.decide(allow: false, approvalID: remoteDelete.id)
                    try await wait({ southClient.activeRun?.approval?.result == false },
                                   "The linked Mac should show that the delete was declined")
                    local.resolveReview(id: delete.id, approved: true)
                    let declined = await trash.value
                    XCTAssertFalse(declined.success)
                    XCTAssertTrue(north.fileExists("old-notes.md"))
                    XCTAssertNil(local.pendingReview)

                    let edit = Task { @MainActor in await binding.create("approved-on-host.txt") }
                    try await wait({
                        southClient.activeRun?.approval?.summary.contains("approved-on-host.txt") == true
                    }, "The same edit review should be visible on both sides")
                    let localEdit = try XCTUnwrap(local.pendingReview)
                    let remoteEdit = try XCTUnwrap(southClient.activeRun?.approval)
                    XCTAssertFalse(north.fileExists("approved-on-host.txt"))
                    local.resolveReview(id: localEdit.id, approved: true)
                    try await wait({ southClient.activeRun?.approval?.result == true },
                                   "The linked Mac should show that the host approved")
                    XCTAssertFalse(southClient.canDecide(approvalID: remoteEdit.id))
                    let committed = await edit.value
                    XCTAssertTrue(committed.success, committed.output)
                    XCTAssertTrue(north.fileExists("approved-on-host.txt"))
                    XCTAssertNil(local.pendingReview)

                    // In the isolated runner the system refuses to nest the
                    // command sandbox. The linked route must then fail closed.
                    if ProcessInfo.processInfo.environment["FUSION_POINT5_NESTED_SANDBOX_DENIED"] == "1" {
                        let command = await binding.handler(.init(callID: UUID().uuidString.lowercased(),
                            grantID: binding.configuration.grantId, toolName: "runCommand",
                            arguments: .init(path: ".", command: "rm -- old-notes.md")), .unmanaged)
                        XCTAssertFalse(command.success, command.output)
                        XCTAssertTrue(command.output.contains("project command sandbox"), command.output)
                        XCTAssertTrue(north.fileExists("old-notes.md"))
                        XCTAssertNil(local.pendingCommandReview)
                    }
                }
                await north.runtime.releaseReply()
                try await wait({ southClient.activeRun?.finish == .complete }, "The reply should finish on the linked Mac")
                if create {
                    let newChat = try XCTUnwrap(north.library.threads.first { $0.messages.first?.content == prompt })
                    XCTAssertEqual(newChat.project?.key, withoutProject ? nil : north.reference.key)
                    XCTAssertEqual(newChat.messages.map(\.content), [prompt, LinkedPhoneWorkspaceRuntime.answer])
                    let target = newChat.id.uuidString.lowercased()
                    try await wait({ southClient.activeRun?.threadID == target },
                                   "The linked Mac should open the new saved chat")
                    if withoutProject {
                        let requests = await north.runtime.requests
                        let bindings = await north.runtime.bindings
                        XCTAssertEqual(requests.count, 1)
                        XCTAssertTrue(bindings.isEmpty, "A new chat without a project gets no project tools")
                        return
                    }
                } else {
                    XCTAssertEqual(north.library.thread(id: northThread)?.messages.map(\.content),
                        ["Question from North", "Answer from North", prompt, LinkedPhoneWorkspaceRuntime.answer])
                }
            }
        }

        left.setShared(false, projectID: try XCTUnwrap(UUID(uuidString: north.projectID)))
        try await wait({ southClient.chats.map(\.threadID) == [unfiledID] && southClient.history.isEmpty },
            "Withdrawing a share must clear the other Mac's chat and history")
        left.setLocalSharingPaused(true)
        XCTAssertNil(left.client)
        XCTAssertNil(left.nearbyWorkspaceLink)
        let northRequests = await north.runtime.requests
        let southRequests = await south.runtime.requests
        XCTAssertEqual(northRequests.count, send ? 1 : 0)
        XCTAssertTrue(southRequests.isEmpty)
    }
    #endif

    func testLibrarySourcesResolveOnlySharedFolders() async throws {
        let f = try await makeNamedChats()
        let made = try await f.makeListedChat(project: f.reference)
        let empty = try await f.library.createThread(project: f.reference)
        let shared = await f.router.linkedLibrarySources(profileID: f.owner, projectServices: f.services, library: f.library,
                                                         sharedProjectIDs: [f.projectID])
        let sources = try XCTUnwrap(shared)
        XCTAssertEqual(sources.projects.map(\.reference.key), [f.reference.key])
        XCTAssertNotNil(sources.projects.first?.lastUsedAtMilliseconds)
        let head = try XCTUnwrap(sources.chatHeads.first { $0.id == made.id })
        XCTAssertEqual(head.madeElsewhere, false)
        XCTAssertEqual(sources.projects.first?.lastUsedAtMilliseconds, head.updatedAtMilliseconds)
        XCTAssertFalse(sources.chatHeads.contains { $0.id == empty.id })
        XCTAssertTrue(sources.activityByThreadID.isEmpty)
        f.resolved.count = 0
        let none = await f.router.linkedLibrarySources(profileID: f.owner, projectServices: f.services, library: f.library,
                                                       sharedProjectIDs: [])
        XCTAssertEqual(none?.projects.count, 0)
        XCTAssertEqual(f.resolved.count, 0, "A folder that is not shared is not looked up")
    }

    func testANamedChatKeepsItsSavedModelOrIsRefused() async throws {
        let fixture = try await makeNamedChatModels([.init(id: "fixture-a", displayName: "Fixture A"),
                                                     .init(id: "fixture-b", displayName: "Fixture B")])
        let models = fixture.models
        let f = try await makeNamedChats(models: fixture)
        let made = try await f.makeListedChat(project: f.reference)
        try models.initializeLibrary(f.library)
        let key = NativeChatModelSelectionKey(ownerID: f.owner, threadID: made.id)
        try models.selectProvider(.llamacpp, for: key)
        try models.selectModel("fixture-b", local: fixture.local, chat: key)

        let handle = try await f.start(made.id)
        XCTAssertEqual(handle.modelName, "Fixture B", "The chat's own model, not the default")
        handle.stop()
        f.router.endPhoneChatAccess(.link("first-link"))

        try models.updateCatalog([.init(id: "fixture-a", displayName: "Fixture A")], for: .llamacpp, routeID: fixture.route)
        await f.expect(.modelUnavailable, "its model is gone") { _ = try await f.start(made.id) }
        XCTAssertEqual(models.choice(for: key)?.modelID, "fixture-b", "The saved choice stays")
    }

    func testANamedChatIsRefusedWithoutAModelList() async throws {
        let f = try await makeNamedChats(bindsModels: false)
        let made = try await f.makeListedChat(project: f.reference)
        await f.expect(.modelUnavailable, "no model list") { _ = try await f.start(made.id) }
        let requests = await f.runtime.requests
        XCTAssertTrue(requests.isEmpty)
    }

    /// Full access of one device never reaches the next device in the same chat, in either order.
    func testEachDeviceOnlyHasItsOwnAccessInASharedChat() async throws {
        let f = try await makeNamedChats()
        let made = try await f.makeListedChat(project: f.reference)
        var earlier: [NativeWorkspaceRunBinding] = []

        for (round, device) in ["full", "asks", "full", "asks"].enumerated() {
            let mayDoAll = device == "full"
            await f.runtime.holdReplies()
            let handle = try await f.start(made.id, link: device, mode: mayDoAll ? .fullAccessV2 : .askForApproval)
            XCTAssertEqual(f.workspaces.list.count, 1, "The chat keeps its workspace")
            let approvals = PhoneApprovals(handle)
            try handle.begin()
            let binding = try await f.binding(round)
            XCTAssertEqual(binding.configuration.allowsOutsidePaths == true, mayDoAll)
            for (index, old) in earlier.enumerated() {
                let late = await old.create("late-\(round)-\(index).txt")
                XCTAssertFalse(late.success, "An earlier run cannot use this one's access")
                XCTAssertFalse(f.fileExists("late-\(round)-\(index).txt"))
            }
            XCTAssertEqual(approvals.asked, 0)

            if mayDoAll {
                let made = await binding.create("full-\(round).txt")
                XCTAssertTrue(made.success, made.output)
                XCTAssertEqual(approvals.asked, 0)
            } else {
                approvals.answer = false
                let declined = await binding.create("declined-\(round).txt")
                XCTAssertFalse(declined.success)
                XCTAssertFalse(f.fileExists("declined-\(round).txt"))
                XCTAssertEqual(approvals.asked, 1, "The second device is asked")
                // The first device is unlinked while the second one's run goes on.
                f.router.endPhoneChatAccess(.link("full"))
                approvals.answer = true
                for name in ["allowed-\(round).txt", "again-\(round).txt"] {
                    let allowed = await binding.create(name)
                    XCTAssertTrue(allowed.success, allowed.output)
                    XCTAssertTrue(f.fileExists(name))
                }
                XCTAssertEqual(approvals.asked, 3, "One answer allows one action")
            }
            XCTAssertFalse(try XCTUnwrap(f.workspaces.list.first).isClosed)
            await f.runtime.releaseReply()
            let finish = try await approvals.finish()
            XCTAssertEqual(finish, .complete)
            earlier.append(binding)
        }
        f.router.endPhoneChatAccess(.link("asks"))
        XCTAssertTrue(try XCTUnwrap(f.workspaces.list.first).isClosed)
        // Every write kept its records in this test's own folders, not in those of the installed app.
        let opened = open(f.folder.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(opened, 0)
        defer { close(opened) }
        let identity = try ProjectDescriptorIdentity.read(opened).fileIdentity
        let saved = try await f.checkpoints.list(project: .init(profileID: f.owner, rootIdentity: identity))
        XCTAssertEqual(saved.count, 6, "One checkpoint for each file")
        XCTAssertTrue(saved.allSatisfy(\.isVerified))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: f.recovery.path).isEmpty)
    }

    func testFileChangesKeepTheirRecoveryRecordsInApplicationSupportByDefault() {
        let access = NativeAgentWorkspaceAccessStore(approvalSettings: NativeAgentApprovalSettings())
        guard case .applicationSupport = access.recoveryLocation else { return XCTFail("The default changed") }
    }

    private func checkLinkedCommand(on host: NamedChats, from client: NativeMacLinkedChatClient) async throws {
        let binding = try await host.binding(0)
        let markerName = "peer-approved.txt"
        let marker = host.folder.appendingPathComponent(markerName)
        let directPath = await binding.handler(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "runCommand",
            arguments: .init(path: ".", command: "/bin/echo linked-command-proof >> " + markerName)), .unmanaged)
        XCTAssertFalse(directPath.success)
        XCTAssertFalse(host.fileExists(markerName))
        XCTAssertNil(client.activeRun?.approval)
        // The product's fixed system PATH supplies the external echo to env.
        // The remote admission policy still rejects absolute operands.
        let command = "env echo linked-command-proof >> " + markerName
        var declineID: String?
        for allow in [false, true] {
            var earlyResult: NativeWorkspaceToolResult?
            let execution = Task { @MainActor in
                let result = await binding.handler(.init(callID: UUID().uuidString.lowercased(),
                    grantID: binding.configuration.grantId, toolName: "runCommand",
                    arguments: .init(path: ".", command: command)), .unmanaged)
                earlyResult = result
                return result
            }
            defer { execution.cancel() }
            try await waitForPoint6("The command review should reach the other Mac") {
                earlyResult != nil || (host.workspaces.list.first?.linkedPhoneReviewOwner?.pendingCommandReview != nil &&
                    client.activeRun?.approval?.result == nil &&
                    client.activeRun?.approval?.id != nil && client.activeRun?.approval?.id != declineID)
            }
            if let earlyResult {
                XCTAssertFalse(host.fileExists(markerName))
                return XCTFail("The tool ended before the other Mac could decide: \(earlyResult.output)")
            }
            let access = try XCTUnwrap(host.workspaces.list.first?.linkedPhoneReviewOwner)
            let local = try XCTUnwrap(access.pendingCommandReview)
            let remote = try XCTUnwrap(client.activeRun?.approval)
            XCTAssertEqual(local.command, command)
            XCTAssertTrue(local.projectWriteDeniedBeforeApproval)
            XCTAssertTrue(remote.summary.contains(command))
            XCTAssertFalse(host.fileExists(markerName))
            try await client.decide(allow: allow, approvalID: remote.id)
            let result = await execution.value
            XCTAssertEqual(result.success, allow, result.output)
            try await waitForPoint6("The linked Mac should see its decision") { client.activeRun?.approval?.result == allow }
            XCTAssertNil(access.pendingCommandReview)
            if allow {
                XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "linked-command-proof\n")
            } else {
                XCTAssertFalse(host.fileExists(markerName))
                declineID = remote.id
            }
        }
    }

    /// Answers a run's questions the way its device would.
    @MainActor private final class PhoneApprovals {
        var answer = false
        private(set) var asked = 0
        private var reason: NativeDeviceLinkBody.FinishReason?

        init(_ handle: NativePhoneRunHandle) {
            Task { @MainActor [self] in
                for await event in handle.events {
                    switch event {
                    case .approval(let id, _): asked += 1; handle.decide(id, answer)
                    case .finished(let value): reason = value
                    case .reply, .approvalEnded: break
                    }
                }
            }
        }

        func finish() async throws -> NativeDeviceLinkBody.FinishReason {
            for _ in 0..<400 {
                if let reason { await Task.yield(); return reason }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw NativeRuntimeError.timedOut
        }
    }

    private struct NamedChatModels {
        let models: NativeChatModelSelectionStore
        let local: NativeModelConnectionStore
        let route: UUID
        let bind: @MainActor (WorkspaceStore) -> Void
        let catalog: @MainActor (LocalProfileID) -> NativeDeviceLinkHost.ModelCatalog
    }

    private final class LinkedCommandDefaults: UserDefaults, @unchecked Sendable {
        private let guardLock = NSLock()
        private var values: [String: Data] = [:]

        override func object(forKey key: String) -> Any? { data(forKey: key) }
        override func data(forKey key: String) -> Data? { guardLock.withLock { values[key] } }
        override func set(_ value: Any?, forKey key: String) {
            guardLock.withLock { values[key] = value as? Data }
        }
    }

    private func makeNamedChatModels(_ options: [NativeChatModelOption], memoryOnly: Bool = false) async throws -> NamedChatModels {
        let defaults: UserDefaults
        if memoryOnly {
            defaults = LinkedCommandDefaults()
        } else {
            let suite = "FusionNamedChatModel-\(UUID())"
            let stored = try XCTUnwrap(UserDefaults(suiteName: suite))
            addTeardownBlock { stored.removePersistentDomain(forName: suite) }
            defaults = stored
        }
        let local = NativeModelConnectionStore(preferences: PerChatMemoryPreferences(), vault: NamedChatVault())
        await local.load()
        try await local.save(kind: .llamacpp, baseURL: "http://127.0.0.1:31079/v1",
                             modelID: XCTUnwrap(options.first).id, apiKeyUpdate: .unchanged)
        // This fixture only checks model choices within one offline test process.
        let models = NativeChatModelSelectionStore(defaults: defaults, synchronize: { true })
        models.load(local: local)
        try models.selectProvider(.llamacpp)
        let route = try XCTUnwrap(local.catalogRouteID(for: .llamacpp))
        try models.updateCatalog(options, for: .llamacpp, routeID: route)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                 openBrowser: { _ in XCTFail("Unexpected browser launch"); return false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                   openBrowser: { _ in XCTFail("Unexpected browser launch"); return false })
        return .init(models: models, local: local, route: route,
                     bind: { $0.bindChatModels(models, local: local, codex: codex, claude: claude, chatGPT: nil) },
                     catalog: { profile in
                         NativeDeviceLinkModelCatalogSource(selection: models, local: local, codex: codex,
                             claude: claude, chatGPT: nil).catalog(profile: profile)
                     })
    }

    @MainActor private final class NamedChatWorkspaces { var list: [WorkspaceStore] = [] }
    @MainActor private final class ResolvedFolders { var count = 0 }

    @MainActor private struct NamedChats {
        let owner: LocalProfileID
        let library: NativeChatLibraryService
        let services: NativeProjectServices
        let router: NativeSettingsWorkspaceRouter
        let reference: NativeChatProjectReference
        let projectID: String
        let runtime: LinkedPhoneWorkspaceRuntime
        let workspaces: NamedChatWorkspaces
        let resolved: ResolvedFolders
        let folder: URL
        let checkpoints: NativeProjectCheckpointStore
        let recovery: URL
        let routeRun: @MainActor (NativeDeviceLinkHost, NativePhoneRunRequest, @escaping @MainActor () -> Bool, (@MainActor () -> Bool)?)
            async throws -> NativePhoneRunHandle
        let run: (NativePhoneRunRequest) async throws -> NativePhoneRunHandle

        func makeListedChat(project: NativeChatProjectReference?) async throws -> NativeChatThreadRecord {
            let chat = try await library.createThread(project: project)
            return try await library.rename(threadID: chat.id, expectedRevision: chat.revision, title: "Saved fixture chat")
        }

        func fileExists(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
        }

        /// The project access that the model got for one run.
        func binding(_ index: Int) async throws -> NativeWorkspaceRunBinding {
            for _ in 0..<400 {
                let bindings = await runtime.bindings
                if bindings.count > index { return bindings[index] }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw NativeRuntimeError.timedOut
        }

        func start(_ thread: UUID, project: UUID? = nil, link: String = "first-link",
                   mode: NativeDeviceLinkMode = .askForApproval) async throws -> NativePhoneRunHandle {
            try await run(.init(id: UUID().uuidString.lowercased(), chatID: "chat-" + link,
                                projectID: project?.uuidString.lowercased() ?? projectID, mode: mode,
                                prompt: "Go on", threadID: thread, linkID: link, namesChat: true))
        }

        func startProjectless(_ thread: UUID, link: String = "first-link",
                              mode: NativeDeviceLinkMode = .askForApproval) async throws -> NativePhoneRunHandle {
            try await run(.init(id: UUID().uuidString.lowercased(), chatID: "chat-" + link, projectID: nil,
                                mode: mode, prompt: "Go on", threadID: thread, linkID: link, namesChat: true))
        }

        func expect(_ code: NativeDeviceLinkBody.ErrorCode, _ name: String, _ start: () async throws -> Void) async {
            do {
                try await start()
                XCTFail("\(name) must be refused")
            } catch {
                XCTAssertEqual((error as? NativePhoneRunAdmissionError)?.reason, code, name)
            }
        }
    }

    private func makeNamedChats(models: NamedChatModels? = nil, bindsModels: Bool = true,
                                allowsProjectless: Bool = false) async throws -> NamedChats {
        var fixture = models
        if fixture == nil, bindsModels {
            fixture = try await makeNamedChatModels([.init(id: "synthetic-phone", displayName: "Synthetic phone")])
        }
        let bindModels = fixture?.bind
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-named-chats-\(UUID())", isDirectory: true)
        let projectURL = root.appendingPathComponent("Synthetic project", isDirectory: true)
        let libraryURL = root.appendingPathComponent("library", isDirectory: true)
        for directory in [root, projectURL, libraryURL] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let owner = LocalProfileID(), budget = ProjectResourceBudget()
        let access = ProjectAccessService(storage: ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget),
                                          bookmarks: PhoneRouterBookmarks(project: projectURL), budget: budget, profileID: owner)
        _ = try await access.loadProfile()
        let window = UUID()
        let selection = try await access.prepareSelection(pickerURL: projectURL, windowID: window, requestID: UUID(),
                                                          persistence: .rememberedWithAgentReading)
        _ = try await access.publishSelection(selection)
        try await access.acknowledgeSelection(selection)
        addTeardownBlock { try await access.closeWindow(window) }
        let grants = try await access.rememberedGrants()
        let record = try XCTUnwrap(grants.first)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(projectURL, displayName: record.displayName))
        let services = NativeProjectServices(profileID: owner, budget: budget, access: access,
            readerFactory: { _ in RecoveryReaderStub(label: "named-chats", gates: RecoveryTestGates()) })
        let library = NativeChatLibraryService(ownerID: owner, profile: LinkedPhoneWorkspaceProfile(owner: owner),
            storage: NativeChatFolderThreadStorage(rootURL: libraryURL, owner: owner))
        await library.load()
        XCTAssertEqual(library.state, .ready)
        let resolved = ResolvedFolders(), workspaces = NamedChatWorkspaces()
        let runtime = LinkedPhoneWorkspaceRuntime(allowsProjectless: allowsProjectless)
        let router = NativeSettingsWorkspaceRouter(activateForNotification: {}, resolvePhoneProjectReference: { grant in
            resolved.count += 1
            guard grant == record else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
            return reference
        })
        let host = NativeDeviceLinkHost(storage: PhoneRouterUnusedSecretStorage())
        let quit = NativeQuitCoordinator(present: { _, _ in XCTFail("This fixture never requests application quit") })
        let stop = NativeAgentRunStopCoordinator()
        let notifications = NativeChatNotificationCoordinator(center: NativeInertChatNotificationCenter(),
            isActive: { true }, isEnabled: { _ in false })
        let provider = NativeLocalModelProvider(kind: .ollama, providerId: "ollama", modelId: "synthetic-phone",
                                                baseUrl: "http://127.0.0.1:3410")
        let checkpoints = NativeProjectCheckpointStore(rootURL: root.appendingPathComponent("checkpoints", isDirectory: true))
        let recovery = root.appendingPathComponent("recovery", isDirectory: true)
        let makeWorkspace: @MainActor (NativeChatLibraryService, NativeProjectServices) -> WorkspaceStore = { library, services in
            let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
                agentApprovalSettings: NativeAgentApprovalSettings(), chatApprovalPreferences: NativeChatApprovalPreferences(),
                isLinkedPhoneWorkspace: true)
            workspace.nativeCloseIsProtected = { true }
            workspace.nativeCompositionIsClear = { true }
            workspace.configureAgentLeases(projectServices: services)
            let configure = workspace.chatAccess.configure
            workspace.chatAccess.configure = { access in
                configure(access)
                access.checkpointStore = checkpoints
                access.recoveryLocation = .custom(recovery)
            }
            for access in workspace.chatAccess.all { workspace.chatAccess.configure(access) }
            bindModels?(workspace)
            workspace.bindChatLibrary(library)
            workspace.projects = services.makeWindow()
            workspaces.list.append(workspace)
            return workspace
        }
        addTeardownBlock { @MainActor in
            router.endPhoneChatAccess(.all)
            for workspace in workspaces.list { _ = await workspace.finishNativeClose()?.value }
        }
        let routeRun: @MainActor (NativeDeviceLinkHost, NativePhoneRunRequest, @escaping @MainActor () -> Bool, (@MainActor () -> Bool)?)
            async throws -> NativePhoneRunHandle = { host, request, isCurrent, localOwnerIsCurrent in
            try await router.startPhoneRun(request, profileID: owner, projectServices: services, library: library, host: host,
                quit: quit, agentStop: stop, notifications: notifications, makeWorkspace: makeWorkspace, macOwnerIsCurrent: localOwnerIsCurrent, isCurrent: isCurrent)
        }
        return .init(owner: owner, library: library, services: services, router: router, reference: reference,
                     projectID: record.id.rawValue.uuidString.lowercased(), runtime: runtime, workspaces: workspaces,
                     resolved: resolved, folder: projectURL, checkpoints: checkpoints, recovery: recovery, routeRun: routeRun,
                     run: { try await routeRun(host, $0, { true }, nil) })
    }

    private func collect(_ stream: AsyncStream<NativePhoneRunEvent>) async throws -> [NativePhoneRunEvent] {
        try await withThrowingTaskGroup(of: [NativePhoneRunEvent].self) { group in
            group.addTask {
                var events: [NativePhoneRunEvent] = []
                for await event in stream { events.append(event) }
                return events
            }
            group.addTask {
                try await Task.sleep(for: .seconds(8))
                throw NativeRuntimeError.timedOut
            }
            defer { group.cancelAll() }
            guard let events = try await group.next() else { throw NativeRuntimeError.cancelled }
            return events
        }
    }
}

private struct NamedChatVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {
        XCTFail("Unexpected fixture credential write")
    }
}

private actor LinkedPhoneWorkspaceProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var nextSequence: UInt64 = 0

    init(owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }

    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        nextSequence += 1
        return try NativeChatMutationID(sequence: nextSequence)
    }
}

/// Simulates only OS bookmark transport. The real access actor still owns the
/// exact remembered grant, directory descriptor, window references and cleanup.
private final class PhoneRouterBookmarks: SecurityScopedBookmarking, @unchecked Sendable {
    private let project: URL
    private let lock = NSLock()
    private var starts = 0
    private var stops = 0
    private let bookmark = Data("synthetic-phone-router-bookmark".utf8)

    init(project: URL) { self.project = project }
    func counts() -> (starts: Int, stops: Int) {
        lock.lock(); defer { lock.unlock() }
        return (starts, stops)
    }
    func start(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard url == project else { return false }
        starts += 1
        return true
    }
    func stop(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        if url == project { stops += 1 }
    }
    func createReadOnly(_ url: URL) throws -> Data {
        guard url == project else { throw ProjectError.permissionLost }
        return bookmark
    }
    func createReadWrite(_ url: URL) throws -> Data { try createReadOnly(url) }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        guard data == bookmark else { throw ProjectError.rootContinuityUnproven }
        return .init(url: project, isStale: false)
    }
}

private struct PhoneRouterUnusedSecretStorage: NativeDeviceLinkSecretStorage {
    func load() throws -> Data? { nil }
    func save(_ data: Data) throws { throw NativeDeviceLinkStorageError.unavailable }
    func delete() throws { }
}

private extension NativeWorkspaceRunBinding {
    func create(_ name: String) async -> NativeWorkspaceToolResult {
        await handler(.init(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId, toolName: "createFile",
                            arguments: .init(path: name, text: "synthetic")), .unmanaged)
    }
}

private actor LinkedPhoneWorkspaceRuntime: LegacyPreparedTestRuntime {
    static let answer = "The synthetic project is ready."
    private(set) var requests: [NativeRuntimeGenerateRequest] = []
    private(set) var bindings: [NativeWorkspaceRunBinding] = []
    private var pending: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    private var replyReleased = false
    private let allowsProjectless: Bool

    init(allowsProjectless: Bool = false) { self.allowsProjectless = allowsProjectless }

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        guard allowsProjectless, request.provider.modelId == "synthetic-phone", request.workspace == nil,
              request.fileAssistance == nil, request.memory == nil, request.browserBinding == nil,
              request.extensionBinding == nil, request.attachments.isEmpty else {
            return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
        }
        return AsyncThrowingStream { continuation in
            Task { await respond(to: request, binding: nil, continuation: continuation) }
        }
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest,
                            toolHandler: NativeWorkspaceToolHandler?,
                            subscriptionBinding: NativeSubscriptionRunBinding?,
                            workspaceBinding: NativeWorkspaceRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        guard let workspaceBinding, request.workspace == workspaceBinding.configuration,
              subscriptionBinding == nil, request.provider.modelId == "synthetic-phone" else {
            return events(for: request)
        }
        return AsyncThrowingStream { continuation in
            Task { await respond(to: request, binding: workspaceBinding, continuation: continuation) }
        }
    }

    private func respond(to request: NativeRuntimeGenerateRequest, binding: NativeWorkspaceRunBinding?,
                         continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request)
        if let binding { bindings.append(binding) }
        continuation.yield(.accepted)
        pending = continuation
        publishReplyIfReady()
    }

    func injectReply(_ event: NativeRuntimeEvent) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while pending == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard let continuation = pending else { throw NativeRuntimeError.timedOut }
        continuation.yield(event)
        if case .completed = event {
            pending = nil
            continuation.finish()
        }
    }

    func holdReplies() { replyReleased = false }

    func releaseReply() {
        replyReleased = true
        publishReplyIfReady()
    }

    private func publishReplyIfReady() {
        guard replyReleased, let continuation = pending else { return }
        pending = nil
        continuation.yield(.delta(Self.answer))
        continuation.yield(.completed(text: Self.answer, finishReason: "stop", usage: nil))
        continuation.finish()
    }

    func cancel(requestID: String) {
        pending?.finish(throwing: NativeRuntimeError.cancelled)
        pending = nil
    }
}

private struct LinkedPhonesInertAuthClient: NativeAuthClient {
    func start(_ attempt: NativeAuthAttempt) async throws -> NativeAuthStart { throw NativeIdentityError.transportUnavailable }
    func exchange(start: NativeAuthStart, code: String, attempt: NativeAuthAttempt) async throws -> NativeSessionGrant { throw NativeIdentityError.transportUnavailable }
    func session(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeSession { throw NativeIdentityError.transportUnavailable }
    func cancel(start: NativeAuthStart, attempt: NativeAuthAttempt) async throws {}
    func revoke(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws {}
    func capabilities(issuer: NativeIssuer) async throws -> NativeCapabilityDescriptor { throw NativeIdentityError.transportUnavailable }
}

private struct LinkedPhonesInertVault: NativeCredentialVault {
    func save(_ token: NativeAccessToken, for key: NativeCredentialKey) async throws {}
    func load(for key: NativeCredentialKey) async throws -> NativeAccessToken? { nil }
    func remove(for key: NativeCredentialKey) async throws {}
}

private struct LinkedPhonesInertMetadata: NativeAccountMetadataStorage {
    func load() async throws -> [NativeStoredAccount] { [] }
    func upsert(_ account: NativeStoredAccount) async throws {}
    func replace(_ account: NativeStoredAccount, expecting prior: NativeStoredAccount?) async throws -> Bool { true }
    func remove(key: NativeAccountKey, matchingSessionId: UUID) async throws {}
    func restore(_ prior: NativeStoredAccount?, replacing: NativeStoredAccount) async throws {}
}

@MainActor
private final class LinkedPhonesInertBrowser: NativeBrowserAuthenticating {
    func authenticate(at url: URL, callbackScheme: String) async throws -> URL { throw NativeIdentityError.invalidCallback }
    func cancel() {}
}
