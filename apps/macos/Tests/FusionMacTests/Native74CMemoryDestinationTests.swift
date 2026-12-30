import AppKit
import ApplicationServices
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class Native74CMemoryDestinationTests: XCTestCase {
    func testDestinationSnapshotRejectsOtherWorkspaceRemovedFolderThreadAndGrantChanges() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("Fusion74CDestination-\(UUID().uuidString)", isDirectory: true)
        let replacement = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("Fusion74CDestination-\(UUID().uuidString)", isDirectory: true)
        for url in [root, replacement] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
        defer { for url in [root, replacement] { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) } }
        let suite = "Fusion74CDestination-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = LocalProfileID()
        let access = NativeMemoryVaultAccess(bookmarks: NativeMemoryGalaxyBookmarks(defaults: defaults))
        try await access.choose(root, profile: owner)
        let grant = try XCTUnwrap(access.grant(owner))
        let vault = try await access.vault(owner, matching: grant)
        for folder in ["shared/Research", "workspaces/selected", "workspaces/selected/Notes",
                       "workspaces/unrelated", "workspaces/unrelated/Private"] { try await vault.makeFolder(folder) }
        let library = NativeChatLibraryService(ownerID: owner, profile: Destination74CProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let first = try await library.createThread(), second = try await library.createThread()
        let chat = NativeChatPaneStore(paneID: UUID(), runtime: Destination74CNoRuntime(), provider: .developerDefault,
            library: library, composerMemoryVaultAccess: access)
        chat.select(threadID: first.id)
        chat.setMemoryToolsEnabled(true)
        chat.setMemoryWorkspace("selected", vaultID: grant.id)
        let options = try await NativeChatMemoryDestinationOptions.capture(chat: chat, owner: owner)
        XCTAssertTrue(options.folders.contains("shared/Research"))
        XCTAssertTrue(options.folders.contains("workspaces/selected/Notes"))
        XCTAssertFalse(options.folders.contains("workspaces/unrelated/Private"))
        for invalid in ["workspaces/unrelated/Private", "shared/Missing", "../outside"] {
            do { try await options.select(invalid, chat: chat, owner: owner); XCTFail("Accepted \(invalid)") }
            catch {}
        }
        try await options.select("workspaces/selected/Notes", chat: chat, owner: owner)
        XCTAssertEqual(chat.memoryDestination, "workspaces/selected/Notes")
        XCTAssertNoThrow(try chat.requireCurrentMemoryDestination(vaultID: grant.id))
        try await vault.move("workspaces/selected/Notes", to: "workspaces/selected/Moved")
        do { try await options.select("workspaces/selected/Notes", chat: chat, owner: owner); XCTFail("Accepted removed folder") }
        catch {}
        chat.select(threadID: second.id)
        chat.setMemoryToolsEnabled(true)
        do { try await options.select("shared", chat: chat, owner: owner); XCTFail("Applied old menu to another chat") }
        catch {}
        XCTAssertNil(chat.memoryDestination)
        chat.select(threadID: first.id)
        let current = try await NativeChatMemoryDestinationOptions.capture(chat: chat, owner: owner)
        chat.setMemoryWorkspace("unrelated", vaultID: grant.id)
        XCTAssertThrowsError(try chat.requireCurrentMemoryDestination(vaultID: grant.id))
        do { try await current.select("shared", chat: chat, owner: owner); XCTFail("Applied old workspace menu") }
        catch {}
        chat.setMemoryWorkspace("selected", vaultID: grant.id)
        try await access.choose(replacement, profile: owner)
        let newGrant = try XCTUnwrap(access.grant(owner))
        XCTAssertThrowsError(try chat.requireCurrentMemoryDestination(vaultID: newGrant.id))
        do { try await current.select("shared", chat: chat, owner: owner); XCTFail("Applied revoked vault menu") }
        catch {}
        let fresh = try await NativeChatMemoryDestinationOptions.capture(chat: chat, owner: owner)
        try await fresh.select("shared", chat: chat, owner: owner)
        XCTAssertNoThrow(try chat.requireCurrentMemoryDestination(vaultID: newGrant.id))
        await chat.retire().value
    }

    func testChatMenuOffersExistingScopedNestedVaultDestination() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        defer { cancelOpenMenus() }
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("Fusion74CDestination-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let suite = "Fusion74CDestination-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = LocalProfileID()
        let access = NativeMemoryVaultAccess(bookmarks: NativeMemoryGalaxyBookmarks(defaults: defaults))
        try await access.choose(root, profile: owner)
        let grant = try XCTUnwrap(access.grant(owner))
        let vault = try await access.vault(owner, matching: grant)
        try await vault.makeFolder("shared/Research")
        try await vault.makeFolder("workspaces/selected")
        try await vault.makeFolder("workspaces/selected/Notes")
        try await vault.makeFolder("workspaces/unrelated")
        try await vault.makeFolder("workspaces/unrelated/Private")
        let library = NativeChatLibraryService(ownerID: owner, profile: Destination74CProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { Destination74CNoRuntime() },
            chatApprovalPreferences: NativeChatApprovalPreferences(defaults: defaults), composerMemoryVaultAccess: access)
        workspace.nativeCloseIsProtected = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.setMemoryToolsEnabled(true)
        chat.setMemoryWorkspace("selected", vaultID: grant.id)
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
        }
        let view = WorkspaceChatActions(workspace: workspace, paneID: paneID, chat: chat,
            localWorker: nil, extraActions: { EmptyView() }, title: { Text("Chat actions") })
            .environment(library).environment(NativeChatModelSelectionStore(defaults: defaults))
            .frame(width: 500, height: 300)
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 500, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Fusion Memory destination 74C \(UUID().uuidString)"
        window.contentView = NSHostingView(rootView: view)
        window.makeKeyAndOrderFront(nil)
        defer { cancelOpenMenus(); window.orderOut(nil); window.close() }
        let actions = try await element("Chat actions")
        XCTAssertEqual(AXUIElementPerformAction(actions, kAXPressAction as CFString), .success)
        let destination = try await element("Memory write destination")
        XCTAssertEqual(AXUIElementPerformAction(destination, kAXPressAction as CFString), .success)
        _ = try await element("Shared")
        _ = try await element("Handoffs")
        let nested = try await element("workspaces/selected/Notes")
        XCTAssertNil(try find("workspaces/unrelated/Private"), "Do not offer another workspace's folders")
        XCTAssertEqual(AXUIElementPerformAction(nested, kAXPressAction as CFString), .success)
        let deadline = ContinuousClock.now + .seconds(3)
        while chat.memoryDestination != "workspaces/selected/Notes", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(chat.memoryDestination, "workspaces/selected/Notes")
    }

    private func element(_ label: String) async throws -> AXUIElement {
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            if let found = try find(label) { return found }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil, "Production chat menu did not expose \(label)")
    }

    private func cancelOpenMenus() {
        var queue = [AXUIElementCreateApplication(getpid())]
        var seen: [AXUIElement] = []
        var menus: [AXUIElement] = []
        while !queue.isEmpty, seen.count < 512 {
            let node = queue.removeFirst()
            if seen.contains(where: { CFEqual($0, node) }) { continue }
            seen.append(node)
            _ = AXUIElementSetMessagingTimeout(node, 0.1)
            var role: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &role)
            if role as? String == kAXMenuRole { menus.append(node) }
            var children: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &children)
            queue.append(contentsOf: children as? [AXUIElement] ?? [])
        }
        for menu in menus.reversed() { _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString) }
    }

    /// Menus can be sibling accessibility surfaces rather than window children.
    private func find(_ label: String) throws -> AXUIElement? {
        var queue = [AXUIElementCreateApplication(getpid())]
        var seen: [AXUIElement] = []
        while !queue.isEmpty {
            let node = queue.removeFirst()
            if seen.contains(where: { CFEqual($0, node) }) { continue }
            seen.append(node)
            guard seen.count < 512 else { throw SidebarCleanupAXError.traversalLimit }
            _ = AXUIElementSetMessagingTimeout(node, 0.25)
            var role: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &role)
            for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                if role as? String == kAXWindowRole && attribute == kAXTitleAttribute { continue }
                var value: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(node, attribute as CFString, &value)
                if value as? String == label { return node }
            }
            var children: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &children)
            queue.append(contentsOf: children as? [AXUIElement] ?? [])
        }
        return nil
    }
}

private actor Destination74CProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private actor Destination74CNoRuntime: LegacyPreparedTestRuntime {
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Memory destination fixture must not invoke a model")
        return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.cancelled) }
    }
    func cancel(requestID: String) {}
}
