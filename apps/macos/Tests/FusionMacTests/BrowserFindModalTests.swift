import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class BrowserFindModalTests: XCTestCase {
    private enum FocusKind: CaseIterable { case address, find }

    func testAgentFileReviewRetiresBothFocusKindsBeforePublishingAndDeclineDoesNotRevive() async throws {
        for kind in FocusKind.allCases {
            let workspace = try browserWorkspace()
            let root = try temporaryRoot()
            let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
            let store = workspace.agentAccess
            var leaseAcquisitions = 0
            store.acquireMutationLease = { _, _ in
                leaseAcquisitions += 1
                return NativeAgentEditorMutationLease {}
            }
            defer {
                store.inputBlockWillBegin = {}
                store.acquireMutationLease = nil
                store.disconnect()
                _ = workspace.finishNativeClose()
                try? FileManager.default.removeItem(at: root)
            }
            let selected = selection(host)
            await store.replaceHost(host, selection: selected)
            store.requireApprovalForSession()
            let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
            let captured = try issue(kind, in: workspace)
            var admissions = 0
            let retire = store.inputBlockWillBegin
            store.inputBlockWillBegin = { [weak workspace, weak store] in
                guard let workspace, let store else { return XCTFail("Owner disappeared") }
                XCTAssertNil(store.pendingReview, "Notification must precede review publication")
                retire()
                self.assertRetired(workspace)
                admissions += 1
            }
            let operation = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(),
                grantID: host.grantID, toolName: "createFile", arguments: .init(path: "declined.txt", text: "no write")), .unmanaged) }
            defer { operation.cancel(); store.resolveReview(approved: false) }
            try await eventually { store.pendingReview != nil }
            XCTAssertEqual(admissions, 1)
            XCTAssertTrue(workspace.hasPendingConfirmation)
            assertRetired(workspace)
            store.resolveReview(id: try XCTUnwrap(store.pendingReview?.id), approved: false)
            XCTAssertFalse(workspace.hasPendingConfirmation)
            XCTAssertFalse(isCurrent(captured, kind: kind, workspace: workspace))
            let result = await operation.value
            XCTAssertFalse(result.success)
            XCTAssertEqual(leaseAcquisitions, 0, "Declining review must not acquire mutation authority")
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("declined.txt").path))
            await host.revoke()
        }
    }

    func testAgentCommandReviewRetiresBothFocusKindsBeforePublishingAndNeverLaunchesOnDecline() async throws {
        for kind in FocusKind.allCases {
            let workspace = try browserWorkspace()
            let root = try temporaryRoot()
            let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
            let commands = try NativeAgentCommandHost(rootURL: root, grantID: host.grantID)
            let store = workspace.agentAccess
            var leaseAcquisitions = 0
            store.acquireCommandLease = { _ in
                leaseAcquisitions += 1
                return NativeAgentEditorMutationLease {}
            }
            defer {
                store.inputBlockWillBegin = {}
                store.acquireCommandLease = nil
                store.disconnect()
                _ = workspace.finishNativeClose()
                try? FileManager.default.removeItem(at: root)
            }
            let selected = selection(host)
            await store.replaceHost(host, selection: selected, commands: commands)
            store.requireApprovalForSession()
            let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
            let captured = try issue(kind, in: workspace)
            var admissions = 0
            let retire = store.inputBlockWillBegin
            store.inputBlockWillBegin = { [weak workspace, weak store] in
                guard let workspace, let store else { return XCTFail("Owner disappeared") }
                XCTAssertNil(store.pendingCommandReview)
                retire(); self.assertRetired(workspace); admissions += 1
            }
            let operation = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(),
                grantID: host.grantID, toolName: "runCommand", arguments: .init(path: ".", command: "sh -c 'touch denied'")), .unmanaged) }
            defer { operation.cancel(); store.resolveReview(approved: false) }
            try await eventually { store.pendingCommandReview != nil }
            XCTAssertEqual(admissions, 1)
            XCTAssertTrue(workspace.hasPendingConfirmation)
            assertRetired(workspace)
            store.resolveReview(id: try XCTUnwrap(store.pendingCommandReview?.id), approved: false)
            XCTAssertFalse(workspace.hasPendingConfirmation)
            XCTAssertFalse(isCurrent(captured, kind: kind, workspace: workspace))
            let result = await operation.value
            XCTAssertFalse(result.success)
            XCTAssertEqual(leaseAcquisitions, 0, "Declining review must not acquire command authority")
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("denied").path))
            await host.revoke(); await commands.revoke()
        }
    }

    func testApplyingWithoutReviewRetiresFocusBeforeMutationAndKeepsExistingLease() async throws {
        for kind in FocusKind.allCases {
            let settings = NativeAgentApprovalSettings()
            settings.setMode(.fullAccess)
            let workspace = try browserWorkspace(settings: settings)
            let root = try temporaryRoot()
            let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
            let store = workspace.agentAccess
            defer { store.inputBlockWillBegin = {}; store.acquireMutationLease = nil; store.disconnect(); _ = workspace.finishNativeClose(); try? FileManager.default.removeItem(at: root) }
            let selected = selection(host)
            await store.replaceHost(host, selection: selected)
            let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
            var admissions = 0, releases = 0
            var captured: UUID?
            store.acquireMutationLease = { [weak workspace] _, _ in
                guard let workspace else { throw NativeRuntimeError.cancelled }
                captured = try self.issue(kind, in: workspace)
                return NativeAgentEditorMutationLease { releases += 1 }
            }
            let retire = store.inputBlockWillBegin
            store.inputBlockWillBegin = { [weak workspace, weak store] in
                guard let workspace, let store else { return XCTFail("Owner disappeared") }
                XCTAssertFalse(store.isApplying)
                XCTAssertNil(store.pendingReview)
                retire(); self.assertRetired(workspace); admissions += 1
            }
            var completion: NativeWorkspaceToolResult?
            let operation = Task { completion = await binding.handler(.init(callID: UUID().uuidString.lowercased(),
                grantID: host.grantID, toolName: "createDirectory", arguments: .init(path: "created")), .unmanaged) }
            defer { operation.cancel(); store.resolveReview(approved: false) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while completion == nil, store.pendingReview == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            if let review = store.pendingReview {
                XCTFail("Full Access unexpectedly requested review for createDirectory")
                store.resolveReview(id: review.id, approved: false)
            }
            while completion == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard let result = completion else {
                operation.cancel(); store.disconnect()
                throw NativeRuntimeError.timedOut
            }
            await operation.value
            XCTAssertTrue(result.success, result.output)
            XCTAssertEqual(admissions, 1); XCTAssertEqual(releases, 1)
            XCTAssertFalse(store.isApplying)
            XCTAssertFalse(isCurrent(try XCTUnwrap(captured), kind: kind, workspace: workspace))
            var isDirectory: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("created").path,
                isDirectory: &isDirectory))
            XCTAssertTrue(isDirectory.boolValue)
            await host.revoke()
        }
    }

    func testChatRetryAndEditConfirmationsRetireBothFocusKindsThroughOwnedPane() async throws {
        let owner = LocalProfileID()
        let user = try NativeChatMessageRecord(role: .user, content: "Original question", createdAt: Date(timeIntervalSince1970: 1))
        let thread = try NativeChatThreadRecord(title: "Question", createdAt: Date(timeIntervalSince1970: 1), messages: [user])
        let storage = NativeChatThreadMemoryStorage(document: try NativeChatLibraryDocument(ownerID: owner, threads: [thread]))
        let library = NativeChatLibraryService(ownerID: owner, profile: BrowserModalProfile(owner), storage: storage)
        await library.load()
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.bindChatLibrary(library)
        let chat = try XCTUnwrap(workspace.chatStore(for: chatID))
        chat.select(threadID: thread.id)
        workspace.add(.browser)
        let browser = try XCTUnwrap(workspace.focusedBrowserSession)
        browser.currentURL = URL(string: "http://127.0.0.1:8080")
        let retire = chat.inputBlockWillBegin
        var admissions = 0
        chat.inputBlockWillBegin = { [weak workspace, weak chat] in
            guard let workspace, let chat else { return XCTFail("Owner disappeared") }
            XCTAssertFalse(chat.hasPendingBranchConfirmation)
            retire(); self.assertRetired(workspace); admissions += 1
        }
        defer { chat.inputBlockWillBegin = {} }
        for kind in FocusKind.allCases {
            for edit in [false, true] {
                let captured = try issue(kind, in: workspace)
                let confirmation = try XCTUnwrap(edit ? chat.makeEditConfirmation(messageID: user.id) : chat.makeRetryConfirmation())
                XCTAssertTrue(workspace.hasPendingConfirmation)
                assertRetired(workspace)
                chat.cancelBranchConfirmation(confirmation)
                XCTAssertFalse(workspace.hasPendingConfirmation)
                XCTAssertFalse(isCurrent(captured, kind: kind, workspace: workspace))
            }
        }
        XCTAssertEqual(admissions, 4)
        XCTAssertEqual(library.thread(id: thread.id), thread)
    }

    func testExternalProjectReadConsentRetiresFocusSynchronouslyWithoutReading() async throws {
        let access = BrowserModalContentAccess(), reader = BrowserModalContentReader()
        let services = NativeProjectServices(profileID: LocalProfileID(), contentAccess: access, fileContentReader: reader)
        let workspace = try browserWorkspace()
        let project = services.makeWindow()
        workspace.projects = project
        defer { _ = workspace.finishNativeClose() }
        let preview = try XCTUnwrap(project.filePreview)
        let grant = ProjectGrantID()
        let selected = ProjectSelectionContext(requestID: UUID(), windowID: project.windowID, profileID: LocalProfileID(),
            grantID: grant, grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([1])),
            displayName: "Fixture", persistence: .sessionOnly)
        let entry = try ProjectEntry(id: .init(grantID: grant,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("file.swift".utf8))])),
            kind: .regularFile, fileIdentity: ProjectFileIdentity(bytes: Data([2])))
        let retire = project.inputBlockWillBegin
        var admissions = 0
        project.inputBlockWillBegin = { [weak workspace, weak preview] in
            guard let workspace, let preview else { return XCTFail("Owner disappeared") }
            XCTAssertFalse(preview.hasPendingConsent)
            retire(); self.assertRetired(workspace); admissions += 1
        }
        defer { project.inputBlockWillBegin = {} }
        for kind in FocusKind.allCases {
            let captured = try issue(kind, in: workspace)
            XCTAssertTrue(preview.request(selection: selected, entry: entry, paneID: UUID(), authorityEpoch: UUID(), isCurrent: { true }))
            XCTAssertTrue(workspace.hasPendingConfirmation)
            assertRetired(workspace)
            XCTAssertTrue(preview.cancelConsent(id: try XCTUnwrap(preview.consent?.id)))
            XCTAssertFalse(workspace.hasPendingConfirmation)
            XCTAssertFalse(isCurrent(captured, kind: kind, workspace: workspace))
        }
        XCTAssertEqual(admissions, 2)
        let reads = await reader.calls, leases = await access.calls
        XCTAssertEqual(reads, 0); XCTAssertEqual(leases, 0)
    }

    func testExternalProfileRecoveryAndDetachedOwnerCannotReviveOrRetireCurrentRequest() throws {
        let workspace = try browserWorkspace()
        let oldServices = NativeProjectServices(profileID: LocalProfileID())
        let oldProject = oldServices.makeWindow()
        workspace.projects = oldProject
        defer { _ = workspace.finishNativeClose() }
        for kind in FocusKind.allCases {
            let captured = try issue(kind, in: workspace)
            // Direct service entry, bypassing WorkspaceStore's command wrapper.
            let confirmation = try XCTUnwrap(oldServices.requestProfileRecovery(from: oldProject.windowID))
            XCTAssertTrue(workspace.hasPendingConfirmation)
            assertRetired(workspace)
            XCTAssertTrue(oldServices.cancelProfileRecoveryConfirmation(confirmation))
            XCTAssertFalse(workspace.hasPendingConfirmation)
            XCTAssertFalse(isCurrent(captured, kind: kind, workspace: workspace))
        }
        let newServices = NativeProjectServices(profileID: LocalProfileID())
        let newProject = newServices.makeWindow()
        workspace.projects = newProject
        for kind in FocusKind.allCases {
            let current = try issue(kind, in: workspace)
            let oldConfirmation = try XCTUnwrap(oldServices.requestProfileRecovery(from: oldProject.windowID))
            XCTAssertFalse(workspace.hasPendingConfirmation)
            XCTAssertTrue(isCurrent(current, kind: kind, workspace: workspace))
            XCTAssertTrue(oldServices.cancelProfileRecoveryConfirmation(oldConfirmation))
            XCTAssertTrue(isCurrent(current, kind: kind, workspace: workspace))
        }
    }

    func testBindingAnAlreadyBlockedProjectRetiresTheExistingRequest() throws {
        for kind in FocusKind.allCases {
            let workspace = try browserWorkspace()
            defer { _ = workspace.finishNativeClose() }
            let captured = try issue(kind, in: workspace)
            let services = NativeProjectServices(profileID: LocalProfileID())
            let project = services.makeWindow()
            let confirmation = try XCTUnwrap(services.requestProfileRecovery(from: project.windowID))
            XCTAssertTrue(isCurrent(captured, kind: kind, workspace: workspace))
            workspace.projects = project
            XCTAssertTrue(workspace.hasPendingConfirmation)
            assertRetired(workspace)
            XCTAssertTrue(services.cancelProfileRecoveryConfirmation(confirmation))
            XCTAssertFalse(workspace.hasPendingConfirmation)
            XCTAssertFalse(isCurrent(captured, kind: kind, workspace: workspace))
        }
    }

    func testReviewOpenedAndClosedBeforeFindFieldAttachesCannotStealResponder() async throws {
        let workspace = try browserWorkspace()
        let services = NativeProjectServices(profileID: LocalProfileID())
        let project = services.makeWindow()
        workspace.projects = project
        defer { _ = workspace.finishNativeClose() }
        let session = try XCTUnwrap(workspace.focusedBrowserSession)
        let captured = try issue(.find, in: workspace)
        let field = NativeBrowserFindTextField()
        var retired = false, focused = false
        field.update(text: "", placeholder: "Find", focusRequestID: captured,
            isFocusRequestCurrent: { self.isCurrent($0, kind: .find, workspace: workspace) },
            admitsInteraction: { workspace.admitsBrowserInteraction(paneID: session.paneID, session: session) },
            onEscape: {}, onFocus: { focused = true }, onRetired: { id in
                workspace.retireBrowserFindFocusRequest(id); retired = true
            })
        defer { field.dismantle() }
        // Entire open/close cycle happens without yielding the main actor.
        let confirmation = try XCTUnwrap(services.requestProfileRecovery(from: project.windowID))
        assertRetired(workspace)
        XCTAssertTrue(services.cancelProfileRecoveryConfirmation(confirmation))
        XCTAssertFalse(workspace.hasPendingConfirmation)
        XCTAssertTrue(workspace.admitsBrowserInteraction(paneID: session.paneID, session: session))

        _ = NSApplication.shared
        let oldPolicy = NSApp.activationPolicy()
        defer { _ = NSApp.setActivationPolicy(oldPolicy) }
        XCTAssertTrue(oldPolicy == .regular || NSApp.setActivationPolicy(.regular))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 200),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: window.frame)
        let sentinel = BrowserModalSentinel(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        content.addSubview(sentinel); window.contentView = content
        defer { window.orderOut(nil); window.close() }
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        try await eventually(dispatchEvents: true) { window.isKeyWindow && NSApp.isActive }
        XCTAssertTrue(window.makeFirstResponder(sentinel))
        field.frame = NSRect(x: 0, y: 80, width: 300, height: 24)
        content.addSubview(field)
        try await eventually(dispatchEvents: true) { retired }
        XCTAssertFalse(focused)
        XCTAssertFalse(field.ownsInputFocus)
        XCTAssertTrue(window.firstResponder === sentinel)
        assertRetired(workspace)
    }

    private func browserWorkspace(settings: NativeAgentApprovalSettings? = nil) throws -> WorkspaceStore {
        let workspace = WorkspaceStore(agentApprovalSettings: settings)
        workspace.add(.browser)
        let session = try XCTUnwrap(workspace.focusedBrowserSession)
        session.currentURL = URL(string: "http://127.0.0.1:8080")
        return workspace
    }

    private func issue(_ kind: FocusKind, in workspace: WorkspaceStore) throws -> UUID {
        XCTAssertFalse(workspace.hasPendingConfirmation)
        switch kind {
        case .address:
            workspace.focusActiveBrowserAddress()
            return try XCTUnwrap(workspace.browserAddressFocusRequest?.requestID)
        case .find:
            XCTAssertTrue(workspace.findActiveBrowser())
            return try XCTUnwrap(workspace.browserFindFocusRequest?.requestID)
        }
    }

    private func isCurrent(_ id: UUID, kind: FocusKind, workspace: WorkspaceStore) -> Bool {
        switch kind {
        case .address: return workspace.browserAddressFocusRequest?.requestID == id
        case .find: return workspace.browserFindFocusRequest?.requestID == id
        }
    }

    private func assertRetired(_ workspace: WorkspaceStore, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(workspace.browserAddressFocusRequest, file: file, line: line)
        XCTAssertNil(workspace.browserFindFocusRequest, file: file, line: line)
    }

    private func selection(_ host: NativeAgentWorkspaceHost) -> ProjectSelectionContext {
        .init(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
    }

    private func temporaryRoot() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp/FusionBrowserModal-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func eventually(dispatchEvents: Bool = false, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline {
            if dispatchEvents {
                for _ in 0..<64 {
                    guard let event = NSApp.nextEvent(matching: [.appKitDefined, .applicationDefined, .systemDefined], until: Date(), inMode: .default, dequeue: true) else { break }
                    NSApp.sendEvent(event)
                }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Expected real transition did not settle")
        if !condition() { throw NativeRuntimeError.cancelled }
    }
}

@MainActor
private final class BrowserModalSentinel: NSView {
    override var acceptsFirstResponder: Bool { true }
}

private actor BrowserModalProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        // These tests create/cancel review values, never admit a mutation.
        throw NativeDeviceProfileError.ownerConflict
    }
}

private actor BrowserModalContentAccess: ProjectContentAccessServing {
    private(set) var calls = 0
    func contentLease(authorization: ProjectFileReadAuthorization) async throws -> any ProjectContentReadLease {
        calls += 1
        throw NativeRuntimeError.cancelled
    }
}

private actor BrowserModalContentReader: ProjectFileContentReading {
    private(set) var calls = 0
    func read(consuming lease: any ProjectContentReadLease) async throws -> EditorDocument {
        calls += 1
        await lease.close()
        throw NativeRuntimeError.cancelled
    }
}
