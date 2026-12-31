import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

#if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_QA_DEVICE_LINK
@MainActor
final class NativeChatConflictSettingsHostedTests: XCTestCase {
    func testM63ReviewedDeletionControlsOnlyAuthorizeDeletionNeedsReviewRows() async throws {
        _ = NSApplication.shared
        let root = try m63Root()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await makeFixture(root: root)
        defer { m63Stop(fixture) }
        let journal = fixture.storage.syncRootURL.appendingPathComponent("chat-sync-v1.json")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        let threads = try XCTUnwrap(saved["threads"] as? [String: [String: Any]])
        // Also retain Trash for non-deletion reasons: eligibility must use the reason, not Trash alone.
        for (raw, row) in threads where ["newerCloudMessages", "writeRefused"].contains(row["conflictReason"] as? String ?? "") {
            let id = try XCTUnwrap(UUID(uuidString: raw))
            let snapshot = try await fixture.storage.syncSnapshot(threadID: id)
            _ = try await fixture.storage.syncTrash(threadID: id, expectedRevision: snapshot.chat.revision,
                deletedAt: Int64(Date.now.timeIntervalSince1970 * 1_000))
        }
        m63Activate(fixture)
        try await waitFor("five reviews and three retained chats") {
            fixture.driver.conflictReviews.count == 5 && fixture.driver.trashed.count == 3
        }
        let host = NSHostingView(rootView: Form {
            NativeAccountSyncSection(connection: fixture.connection, chatSync: fixture.driver,
                                     vaultSync: nil, library: fixture.library)
        }.formStyle(.grouped).environment(\.measuresChatSyncSettingsControls, true)
            .environment(\.appearsActive, true))
        let window = m63Window(host, width: 700, height: 650)
        defer { window.orderOut(nil); window.close() }
        let disclosure = try await control(.disclosure, in: host)
        try click(disclosure, at: NSPoint(x: disclosure.bounds.minX - 8, y: disclosure.bounds.midY), in: window)
        _ = try await control(.review(fixture.deletedID), in: host)

        _ = try await control(.deleteEverywhere(fixture.deletedID), in: host)
        XCTAssertNil(find(.deleteAll, in: host), "One eligible row must not offer a batch action")
        for review in fixture.driver.conflictReviews where review.reason != .deletionNeedsReview {
            XCTAssertNil(find(.deleteEverywhere(review.id), in: host))
        }
        for tombstone in fixture.driver.trashed {
            _ = try await control(.undo(tombstone.chatId), in: host)
        }

        try await Task.sleep(for: .milliseconds(400))
        // Undo is safe here: the existing driver restores locally and the held run prevents background sync.
        try click(await control(.undo(fixture.deletedID), in: host), in: window)
        try await waitFor("Undo to restore the exact reviewed chat") {
            fixture.library.thread(id: fixture.deletedID) != nil &&
                !fixture.driver.trashed.contains { $0.chatId == fixture.deletedID }
        }
        let restored = try await fixture.storage.syncSnapshot(threadID: fixture.deletedID)
        XCTAssertEqual(restored.messages.map(\.text), ["Synthetic message for Weekend errands"])
        XCTAssertNil(find(.deleteEverywhere(fixture.deletedID), in: host))
    }

    func testM63TwentyLongReviewedTitlesKeepDeleteAndUndoReachable() async throws {
        _ = NSApplication.shared
        let root = try m63Root()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await makeFixture(root: root)
        defer { m63Stop(fixture) }
        let journal = fixture.storage.syncRootURL.appendingPathComponent("chat-sync-v1.json")
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        var rows = [String: SavedReview]()
        var ids = [UUID]()
        for index in 0..<20 {
            let title = String(format: "%02d · ", index) + String(repeating: "Long planning title with retained decisions ", count: 4)
            let id: UUID
            if index == 0 { id = fixture.deletedID }
            else {
                id = try await seedChat(title, storage: fixture.storage)
                let snapshot = try await fixture.storage.syncSnapshot(threadID: id)
                _ = try await fixture.storage.syncTrash(threadID: id, expectedRevision: snapshot.chat.revision,
                    deletedAt: Int64(Date.now.timeIntervalSince1970 * 1_000))
            }
            ids.append(id)
            rows[id.uuidString] = SavedReview(chat: .init(chatId: id.uuidString,
                revision: String(repeating: "a", count: 64), title: title, createdAt: 1_000,
                updatedAt: 2_000, pinned: false, archived: false, summary: nil),
                conflictReason: .deletionNeedsReview, reviewCopy: nil)
        }
        saved["threads"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rows))
        try JSONSerialization.data(withJSONObject: saved).write(to: journal, options: .atomic)
        m63Activate(fixture)
        try await waitFor("twenty long-title deletion reviews") {
            fixture.driver.conflictReviews.count == 20 && fixture.driver.trashed.count == 20
        }
        for width in [620.0, 700.0] {
            let host = NSHostingView(rootView: Form {
                NativeAccountSyncSection(connection: fixture.connection, chatSync: fixture.driver,
                                         vaultSync: nil, library: fixture.library)
            }.formStyle(.grouped).environment(\.measuresChatSyncSettingsControls, true)
                .environment(\.appearsActive, true))
            let window = m63Window(host, width: width, height: 650)
            defer { window.orderOut(nil); window.close() }
            let disclosure = try await control(.disclosure, in: host)
            try click(disclosure, at: NSPoint(x: disclosure.bounds.minX - 8, y: disclosure.bounds.midY), in: window)
            try await Task.sleep(for: .milliseconds(400))
            let all = try await control(.deleteAll, in: host)
            let firstID = try XCTUnwrap(ids.first)
            let first = try await control(.review(firstID), in: host)
            let headerRect = all.convert(all.bounds, to: host)
            let firstRect = first.convert(first.bounds, to: host)
            if host.isFlipped {
                XCTAssertLessThan(headerRect.midY, firstRect.midY, "Batch action belongs above the list")
            } else {
                XCTAssertGreaterThan(headerRect.midY, firstRect.midY, "Batch action belongs above the list")
            }

            for review in fixture.driver.conflictReviews {
                try await waitFor("long review row \(review.id) mounted") {
                    self.m63Marker(.review(review.id), in: host) != nil
                }
                let marker = try XCTUnwrap(m63Marker(.review(review.id), in: host))
                let scroll = try XCTUnwrap(marker.enclosingScrollView, "The Settings form scrolls")
                let clip = scroll.contentView
                let row = marker.convert(marker.bounds, to: clip)
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: row.midY - clip.bounds.height / 2))
                scroll.reflectScrolledClipView(clip)
                host.layoutSubtreeIfNeeded()
                let remove = try await control(.deleteEverywhere(review.id), in: host)
                let undo = try await control(.undo(review.id), in: host)
                let removeFrame = remove.convert(remove.bounds, to: host)
                let undoFrame = undo.convert(undo.bounds, to: host)
                XCTAssertFalse(removeFrame.insetBy(dx: 1, dy: 1).intersects(undoFrame.insetBy(dx: 1, dy: 1)))
                for frame in [removeFrame, undoFrame] {
                    XCTAssertGreaterThan(frame.width, 40)
                    XCTAssertGreaterThan(frame.height, 12)
                    XCTAssertGreaterThanOrEqual(frame.minX, host.bounds.minX)
                    XCTAssertLessThanOrEqual(frame.maxX, host.bounds.maxX)
                    XCTAssertGreaterThanOrEqual(frame.minY, host.bounds.minY - 1)
                    XCTAssertLessThanOrEqual(frame.maxY, host.bounds.maxY + 1)
                }
                XCTAssertTrue(marker.visibleRect.height > 0, "Every long title must remain reachable by scrolling")
            }
        }
    }

    private func m63Root() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-m63-settings-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        return root
    }

    private func m63Activate(_ fixture: Fixture) {
        fixture.driver.activate(fixture.driver.input(connection: fixture.connection, library: fixture.library),
                                connection: fixture.connection, library: fixture.library, restart: true)
    }

    private func m63Stop(_ fixture: Fixture) {
        fixture.driver.activate(.init(account: nil, profile: nil, storage: nil, grant: nil,
            advertised: false, consented: false), connection: fixture.connection, library: nil)
        fixture.library.releaseRun(fixture.heldRun)
    }

    private func m63Window<V: View>(_ host: NSHostingView<V>, width: CGFloat, height: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func m63Marker(_ control: ChatSyncSettingsMarker.Control, in view: NSView) -> ChatSyncSettingsMarker? {
        if let marker = view as? ChatSyncSettingsMarker, marker.control == control { return marker }
        for child in view.subviews {
            if let marker = m63Marker(control, in: child) { return marker }
        }
        return nil
    }

    func testConflictControlsOpenExactChatsAndUndoDeletion() async throws {
        _ = NSApplication.shared
        let captures = try captureFolder()
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-conflict-settings-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await makeFixture(root: root)
        defer {
            fixture.driver.activate(.init(account: nil, profile: nil, storage: nil, grant: nil,
                advertised: false, consented: false), connection: fixture.connection, library: nil)
            fixture.library.releaseRun(fixture.heldRun)
        }
        let input = fixture.driver.input(connection: fixture.connection, library: fixture.library)
        fixture.driver.activate(input, connection: fixture.connection, library: fixture.library)
        try await waitFor("the five saved reviews and the deleted chat") {
            fixture.driver.conflictReviews.count == 5 && fixture.driver.trashed.map(\.chatId) == [fixture.deletedID]
        }

        let router = NativeSettingsWorkspaceRouter(activateForNotification: {})
        let workspace = WorkspaceStore(makeChatRuntime: { ConflictSettingsIdleRuntime() })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(fixture.library)
        workspace.selectChat(threadID: fixture.differingID)
        let workspaceWindow = ConflictSettingsRouteWindow(contentRect: .zero, styleMask: .borderless,
                                                            backing: .buffered, defer: true)
        workspaceWindow.isReleasedWhenClosed = false
        router.register(window: workspaceWindow, workspace: workspace)
        defer { router.unregister(workspace: workspace); workspaceWindow.close() }
        try await waitFor("the original chat to be selected") {
            workspace.isShowingNotificationChat(fixture.differingID)
        }

        let appearances: [NSAppearance.Name] = captures == nil ? [.aqua] : [.aqua, .darkAqua]
        for appearance in appearances {
            let dark = appearance == .darkAqua
            let host = NSHostingView(rootView: Form {
                NativeAccountSyncSection(connection: fixture.connection, chatSync: fixture.driver,
                                         vaultSync: nil, library: fixture.library)
            }
            .formStyle(.grouped)
            .environment(router)
            .environment(\.measuresChatSyncSettingsControls, true)
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.appearsActive, true))
            let bounds = NSRect(x: 0, y: 0, width: 700, height: 650)
            let window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }

            _ = try await control(.syncToggle, in: host)
            let disclosure = try await control(.disclosure, in: host)
            XCTAssertNil(find(.open(fixture.differingID), in: host))
            // The standard Form disclosure places its chevron eight points before the label.
            try click(disclosure, at: NSPoint(x: disclosure.bounds.minX - 8, y: disclosure.bounds.midY), in: window)
            for review in fixture.driver.conflictReviews {
                _ = try await control(.review(review.id), in: host)
            }
            _ = try await control(.open(fixture.differingID), in: host)
            _ = try await control(.open(fixture.openID), in: host)
            _ = try await control(.undo(fixture.deletedID), in: host)
            // SwiftUI mounts the rows before the disclosure's clipping animation finishes.
            try await Task.sleep(for: .milliseconds(400))
            host.layoutSubtreeIfNeeded()
            if let captures {
                try savePicture(host, to: captures.appendingPathComponent(dark ? "conflicts-dark.png" : "conflicts-light.png"))
            }
            guard appearance == appearances.last else { continue }

            try click(await control(.open(fixture.differingID), in: host), in: window)
            try await waitFor("Open copy to select the saved copy") { workspace.isShowingNotificationChat(fixture.copyID) }
            XCTAssertFalse(workspace.isShowingNotificationChat(fixture.differingID))

            try click(await control(.open(fixture.openID), in: host), in: window)
            try await waitFor("Open chat to select Garden notes") { workspace.isShowingNotificationChat(fixture.openID) }

            XCTAssertNil(fixture.library.thread(id: fixture.deletedID))
            try click(await control(.undo(fixture.deletedID), in: host), in: window)
            try await waitFor("Undo delete to restore the chat in the local library") {
                fixture.driver.trashed.isEmpty && fixture.library.thread(id: fixture.deletedID) != nil
            }
            let restored = try await fixture.storage.syncSnapshot(threadID: fixture.deletedID)
            XCTAssertEqual(restored.chat.title, "Weekend errands")
            XCTAssertEqual(restored.messages.map(\.text), ["Synthetic message for Weekend errands"])
            XCTAssertEqual(fixture.driver.conflictReviews.count, 5)
            _ = try await control(.open(fixture.deletedID), in: host)
            XCTAssertNil(find(.undo(fixture.deletedID), in: host))
        }
    }

    private func control(_ id: ChatSyncSettingsMarker.Control, in host: NSView) async throws -> ChatSyncSettingsMarker {
        try await waitFor("the mounted Settings control \(id)") {
            host.layoutSubtreeIfNeeded()
            return find(id, in: host) != nil
        }
        return try XCTUnwrap(find(id, in: host))
    }

    private func find(_ id: ChatSyncSettingsMarker.Control, in view: NSView) -> ChatSyncSettingsMarker? {
        if let marker = view as? ChatSyncSettingsMarker, marker.control == id,
           !marker.isHiddenOrHasHiddenAncestor, !marker.visibleRect.isEmpty {
            return marker
        }
        for child in view.subviews {
            if let marker = find(id, in: child) { return marker }
        }
        return nil
    }

    private func click(_ marker: ChatSyncSettingsMarker, at localPoint: NSPoint? = nil, in window: NSWindow) throws {
        let center = NSPoint(x: marker.bounds.midX, y: marker.bounds.midY)
        let point = marker.convert(localPoint ?? center, to: nil)
        XCTAssertTrue(marker.window === window)
        let root = try XCTUnwrap(window.contentView)
        XCTAssertTrue(root.bounds.contains(root.convert(point, from: nil)))
        func event(_ kind: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0))
        }
        window.makeKeyAndOrderFront(nil)
        let release = try event(.leftMouseUp)
        window.postEvent(release, atStart: true)
        window.sendEvent(try event(.leftMouseDown))
        if let remaining = NSApp.nextEvent(matching: [.leftMouseUp], until: .distantPast,
                                           inMode: .default, dequeue: true) {
            if remaining.windowNumber == window.windowNumber { window.sendEvent(remaining) }
            else { NSApp.postEvent(remaining, atStart: true) }
        }
    }

    private func waitFor(_ description: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        _ = try XCTUnwrap(predicate() ? true : nil, "Timed out waiting for \(description)")
    }

    private func captureFolder() throws -> URL? {
        guard let path = ProcessInfo.processInfo.environment["FUSION_SETTINGS_CONFLICT_CAPTURES"] else { return nil }
        let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        let contents = try FileManager.default.contentsOfDirectory(atPath: root.path)
        return try XCTUnwrap(contents.isEmpty ? root : nil, "Supply a new, empty private capture folder")
    }

    private func savePicture(_ host: NSView, to url: URL) throws {
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: url, options: .withoutOverwriting)
    }

    private struct Fixture {
        let connection: NativeConnectionStore
        let driver: NativeChatSyncDriver
        let library: NativeChatLibraryService
        let storage: NativeChatFolderThreadStorage
        let heldRun: NativeChatRunOwner
        let differingID: UUID
        let copyID: UUID
        let openID: UUID
        let deletedID: UUID
    }

    private struct SavedReview: Encodable {
        let chat: NativeHostedChatSyncChat
        let conflict = true
        let conflictReason: NativeChatSyncCoordinator.ConflictReason
        let reviewCopy: UUID?
        let messageIDs: Set<String> = []
    }

    private func makeFixture(root: URL) async throws -> Fixture {
        let issuer = try NativeIssuer("https://sync.example.invalid")
        let account = try NativeAccount(ownerId: "settings-fixture", displayName: "Settings fixture",
                                        email: "fixture@example.invalid")
        let expiresAt = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down) + 600)
        let session = try NativeSession(issuer: issuer, sessionId: UUID(), account: account,
                                        expiresAt: expiresAt, capabilities: NativeCapability.allCases,
                                        consentScopes: [.chatSync])
        let token = try NativeAccessToken("fna1_" + String(repeating: "q", count: 43))
        let authority = ConflictSettingsAuthority(session: session, token: token)
        let metadata = NativeAccountMetadataStore(rootURL: root.appendingPathComponent("account", isDirectory: true))
        try await metadata.upsert(NativeStoredAccount(session: session))
        let connection = NativeConnectionStore(client: authority, handshakeClient: authority, vault: authority,
                                                metadata: metadata, installationID: authority)
        connection.loadAccounts()
        await connection.waitForCurrentOperation()
        XCTAssertEqual(connection.connected, session)
        let hosted = try XCTUnwrap(connection.hostedSession)
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        XCTAssertTrue(hosted.hasCurrentChatSyncConsent && hosted.advertisesChatSync)

        let profile = NativeDeviceProfileStore(rootURL: root)
        let owner = try await profile.bootstrap()
        let storage = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        let reviewTitles: [(String, NativeChatSyncCoordinator.ConflictReason)] = [
            ("Camping checklist", .differingMessages), ("Garden notes", .messageRefused),
            ("Library trip", .newerCloudMessages), ("Weekend errands", .deletionNeedsReview),
            ("Workshop ideas", .writeRefused)
        ]
        let copyID = try await seedChat("Camping checklist (copy)", storage: storage)
        var ids: [String: UUID] = [:]
        var reviews: [String: SavedReview] = [:]
        for (title, reason) in reviewTitles {
            let id = try await seedChat(title, storage: storage)
            ids[title] = id
            reviews[id.uuidString] = SavedReview(chat: .init(chatId: id.uuidString,
                revision: String(repeating: "a", count: 64), title: title, createdAt: 1_000,
                updatedAt: 2_000, pinned: false, archived: false, summary: nil),
                conflictReason: reason, reviewCopy: reason == .differingMessages ? copyID : nil)
        }
        let differingID = try XCTUnwrap(ids["Camping checklist"])
        let deletedID = try XCTUnwrap(ids["Weekend errands"])
        let openID = try XCTUnwrap(ids["Garden notes"])
        let coordinator = NativeChatSyncCoordinator(storage: storage)
        _ = try await coordinator.setEnabled(true, binding: .init(key: session.key, profile: owner), authorize: {})
        let deleting = try await storage.syncSnapshot(threadID: deletedID)
        _ = try await storage.syncTrash(threadID: deletedID, expectedRevision: deleting.chat.revision,
            deletedAt: Int64(Date.now.timeIntervalSince1970 * 1_000))
        let journal = storage.syncRootURL.appendingPathComponent("chat-sync-v1.json")
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        saved["threads"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reviews))
        try JSONSerialization.data(withJSONObject: saved).write(to: journal, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)

        await library.load()
        // Hold a local reservation so the automatic sync loop stays idle. Undo restores locally.
        let heldRun = NativeChatRunOwner(paneID: UUID(), threadID: differingID, selectionGeneration: 0,
                                         requestID: UUID().uuidString)
        try library.reserveRun(heldRun)
        XCTAssertFalse(library.isIdleForChatSync)
        return Fixture(connection: connection, driver: NativeChatSyncDriver(), library: library, storage: storage,
                       heldRun: heldRun, differingID: differingID, copyID: copyID, openID: openID, deletedID: deletedID)
    }

    private func seedChat(_ title: String, storage: NativeChatFolderThreadStorage) async throws -> UUID {
        let id = UUID()
        let chat = NativeChatSyncChat(chatId: id, revision: 1, title: title, createdAt: 1_000,
                                     updatedAt: 2_000, pinned: false, archived: false)
        let message = NativeChatSyncMessage(chatId: id, messageId: UUID(), createdAt: 2_000, role: .user,
                                            text: "Synthetic message for \(title)")
        _ = try await storage.mergeSyncSnapshot(.init(chat: chat, messages: [message]), expectedLocalRevision: nil)
        return id
    }
}

private struct ConflictSettingsAuthority: NativeAuthClient, NativeHostedHandshaking, NativeCredentialVault,
                                          NativeInstallationIDProviding {
    let session: NativeSession
    let token: NativeAccessToken

    func start(_ attempt: NativeAuthAttempt) async throws -> NativeAuthStart { throw NativeIdentityError.invalidProtocol }
    func exchange(start: NativeAuthStart, code: String, attempt: NativeAuthAttempt) async throws -> NativeSessionGrant {
        throw NativeIdentityError.invalidProtocol
    }
    func session(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeSession {
        guard issuer == session.issuer, accessToken == token else { throw NativeIdentityError.invalidProtocol }
        return session
    }
    func cancel(start: NativeAuthStart, attempt: NativeAuthAttempt) async throws { throw NativeIdentityError.invalidProtocol }
    func revoke(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws { throw NativeIdentityError.invalidProtocol }
    func capabilities(issuer: NativeIssuer) async throws -> NativeCapabilityDescriptor {
        .init(issuer: issuer, capabilities: NativeCapability.allCases)
    }
    func handshake(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeHostedHandshake {
        _ = try await session(issuer: issuer, accessToken: accessToken)
        return .init(serverVersion: "1.0", protocolVersion: 1, minClientProtocol: 1, maxClientProtocol: 1,
                     capabilities: [NativeSession.chatSyncCapability])
    }
    func save(_ token: NativeAccessToken, for key: NativeCredentialKey) async throws {
        throw NativeIdentityError.invalidProtocol
    }
    func load(for key: NativeCredentialKey) async throws -> NativeAccessToken? {
        key == session.credentialKey ? token : nil
    }
    func remove(for key: NativeCredentialKey) async throws { throw NativeIdentityError.invalidProtocol }
    func identifier() async -> UUID? { nil }
}

private struct ConflictSettingsIdleRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Opening a saved chat unexpectedly started a model request")
        return AsyncThrowingStream { $0.finish() }
    }
    func cancel(requestID: String) async {}
}

private final class ConflictSettingsRouteWindow: NSWindow {
    override func makeKeyAndOrderFront(_ sender: Any?) {}
}
#endif
