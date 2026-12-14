import AppKit
import FusionCore
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class SettingsLayoutTests: XCTestCase {
    func testEverySettingsTabStartsImmediatelyBelowTitleBar() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let headings: [(NativeSettingsTab, String)] = [
            (.models, "Local & API models"), (.usage, "Usage limits"), (.account, "Fusion account"),
            (.agentAccess, "How should Fusion actions be approved?"),
            (.extensions, "Skills, tools & workflows"), (.folderAccess, "Manage folder access"),
            (.terminal, "Shell setup"), (.connectedServers, "SSH hosts"),
            (.notifications, "Notification permission"), (.diagnostics, "CLI compatibility"),
            (.general, "Appearance"),
        ]
        XCTAssertEqual(Set(headings.map { $0.0 }), Set(NativeSettingsTab.allCases))
        for (tab, heading) in headings {
            let suite = "FusionSettingsLayout-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(tab.rawValue, forKey: NativeSettingsTab.storageKey)
            let serverRoot = URL(fileURLWithPath: "/private/tmp/" + suite, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: serverRoot) }
            let sshStore = tab == .connectedServers ? NativeSSHStore(directory: serverRoot) : nil
            if let sshStore {
                let host = try sshStore.add(name: "Fixture server", hostname: "127.0.0.1", port: 22222,
                                            user: "fixture", authentication: .agent)
                try sshStore.recordCheck(.succeeded, for: host)
            }
            let usage = tab == .usage ? NativeModelUsageStore(rootURL: serverRoot, ownerID: LocalProfileID()) : nil
            await usage?.load()
            let root = FusionSettingsView(modelUsage: usage, sshStore: sshStore, notificationStatus: { .authorized })
                .environment(NativeSettingsWorkspaceRouter())
                .environment(NativeConnectionStore(metadata: NativeAccountMetadataStore(
                    rootURL: FileManager.default.temporaryDirectory.appendingPathComponent(suite))))
                .environment(modelStore())
                .environment(NativeClaudeSubscriptionStore(factory: { ClaudeSettingsLayoutClient() }, openBrowser: { _ in
                    XCTFail("Settings layout must never open consent"); return false
                }))
                .defaultAppStorage(defaults)
            let window = host(root, title: "Settings layout \(tab.rawValue)", height: 560,
                              width: FusionSettingsView.defaultWidth, styleMask: [.titled])
            defer { window.close() }

            let picker = try await frame("Models", in: window)
            if tab == .models {
                let lastTab = try await frame("General", in: window)
                let content = window.convertToScreen(window.contentLayoutRect)
                XCTAssertGreaterThanOrEqual(picker.minX - content.minX, 8, "First tab fits inside the default window")
                XCTAssertGreaterThanOrEqual(content.maxX - lastTab.maxX, 8, "Last tab fits inside the default window")
            }
            let screenTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
            let contentTop = screenTop - window.convertToScreen(window.contentLayoutRect).maxY
            XCTAssertEqual(picker.minY - contentTop, 12, accuracy: 12, "\(tab.title) tab row under the title bar")
            let firstContent = try await frame(heading, in: window)
            if tab == .notifications { _ = try await frame("Allowed", in: window) }
            if tab == .diagnostics { _ = try await frame("Claude workspace rejections", in: window) }
            if tab == .connectedServers {
                _ = try await frame("Fixture server, fixture@127.0.0.1 · Port 22222, Last check: Connection test succeeded.",
                                    role: kAXButtonRole, in: window)
                for label in ["Add SSH Host…", "Test", "Rename…", "Remove Host…"] {
                    _ = try await frame(label, role: kAXButtonRole, in: window)
                }
                XCTAssertNil(try checkedAX("Open Remote Terminal") {
                    try sidebarCleanupFindAX(windowTitle: window.title, label: "Open Remote Terminal")
                })
            }
            XCTAssertGreaterThanOrEqual(firstContent.minY, picker.maxY, "\(tab.title) content below the tabs")
            XCTAssertLessThanOrEqual(firstContent.minY - picker.maxY, 64, "\(tab.title) first control below the tab row")
            if tab == .models {
                let general = try XCTUnwrap(checkedAX("General") {
                    try sidebarCleanupFindAX(windowTitle: window.title, label: "General")
                })
                XCTAssertEqual(AXUIElementPerformAction(general, kAXPressAction as CFString), .success)
                _ = try await frame("Appearance", in: window)
                XCTAssertEqual(defaults.string(forKey: NativeSettingsTab.storageKey), NativeSettingsTab.general.rawValue)

                XCTAssertTrue(window.styleMask.contains(.resizable), "Settings enables native window resizing")
                let largerSize = CGSize(width: 760, height: 640)
                window.setContentSize(largerSize)
                let firstLargerTab = try await frame("Models", in: window)
                let resizedContent = window.convertToScreen(window.contentLayoutRect)
                XCTAssertEqual(resizedContent.size, largerSize)
                XCTAssertEqual(firstLargerTab.minY - (screenTop - resizedContent.maxY), 12, accuracy: 12,
                    "The tab row stays beneath the title bar after resizing")
            }
        }
    }

    func testConnectedSubscriptionsShareHeaderStatusActionAndDisclosureGeometry() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let owned = FakeAccountClient(existing: true)
        let registration = UUID()
        let chatGPT = NativeChatGPTConnectionStore(backend: .init(
            snapshot: { .init(hostID: "urn:uuid:" + UUID().uuidString.lowercased(), entry: .init(id: registration, status: .active)) },
            create: { throw NativeChatGPTConnectionError.unavailable },
            account: { _, _, _ in owned },
            signOut: { _, _ in XCTFail("Settings layout must never sign out") }
        ), openBrowser: { _ in XCTFail("Settings layout must never open consent"); return false })
        let claude = NativeClaudeSubscriptionStore(factory: { ClaudeSettingsLayoutClient() }, openBrowser: { _ in
            XCTFail("Settings layout must never open consent"); return false
        })
        chatGPT.restoreOnce()
        claude.reconnectSavedAccount()
        let view = ModelsSettingsView().environment(modelStore()).environment(claude)
            .environment(\.chatGPTConnections, chatGPT)
        let window = host(view, title: "Subscription card layout", height: 560)
        defer { window.close() }

        var headerInsets: [CGFloat] = []
        for (name, subtitle, statusID, buttonID, disclosureLabel) in [
            ("ChatGPT", "Used for chats and for Codex agent work.", "chatGPT.connectionStatus", "chatGPT.disconnect", "Available ChatGPT models"),
            ("Claude Code", "Runs Claude Code by Anthropic on your own Claude account. Fusion never sees your sign-in.", "subscription.claude.connectionStatus", "subscription.claude.disconnect", "Available subscription models"),
        ] {
            let action = try await frame(buttonID, role: kAXButtonRole, in: window)
            let actionElement = try XCTUnwrap(checkedAX(buttonID) {
                try sidebarCleanupFindAX(windowTitle: window.title, label: buttonID, role: kAXButtonRole)
            })
            let labels = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { attribute -> String? in
                var value: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(actionElement, attribute as CFString, &value)
                return value as? String
            }
            XCTAssertTrue(labels.contains("Disconnect"), "\(name) uses the shared Disconnect label")
            let title = try await frame(name, in: window)
            let detail = try await frame(subtitle, in: window)
            let status = try await frame(statusID, in: window)
            let models = try await frame(disclosureLabel, in: window)
            XCTAssertEqual(title.minX, detail.minX, accuracy: 2, "\(name) title and subtitle share a header column")
            XCTAssertEqual(detail.minY - title.maxY, 4, accuracy: 4, "\(name) subtitle directly follows its title")
            XCTAssertLessThanOrEqual(detail.maxY, status.minY, "\(name) status is below the header")
            XCTAssertEqual(status.midY, action.midY, accuracy: 4, "\(name) status and action share one row")
            XCTAssertGreaterThan(action.minX, status.maxX, "\(name) action is to the right of status")
            XCTAssertGreaterThanOrEqual(models.minY, action.maxY, "\(name) model disclosure follows the action row")
            headerInsets.append(title.minX - models.minX)
        }
        XCTAssertGreaterThan(headerInsets[0], 16, "The header reserves space for the leading icon")
        XCTAssertEqual(headerInsets[0], headerInsets[1], accuracy: 2, "Both headers use the same inset")
        await chatGPT.cancelSignIn()
        await claude.disconnect()
    }

    func testClaudeWordingAndStatusReflectDisconnectedAndCheckedSignIn() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let claude = NativeClaudeSubscriptionStore(factory: { ClaudeSettingsLayoutClient() }, openBrowser: { _ in
            XCTFail("Settings layout must never open consent"); return false
        })
        let window = host(NativeClaudeSubscriptionSettingsSection(subscription: claude),
                          title: "Disconnected Claude settings", height: 560)
        defer { window.close() }
        let subtitle = "Runs Claude Code by Anthropic on your own Claude account. Fusion never sees your sign-in."
        _ = try await frame(subtitle, in: window)
        _ = try await frame("Not connected", in: window)
        _ = try await frame("Connect Claude Code", role: kAXButtonRole, in: window)
        claude.reconnectSavedAccount()
        _ = try await frame(subtitle, in: window)
        _ = try await frame("Connected · Claude Pro", in: window)
        _ = try await frame("subscription.claude.disconnect", role: kAXButtonRole, in: window)
        await claude.disconnect()
    }

    func testChatGPTSignInActionUsesPlanWording() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let connections = NativeChatGPTConnectionStore(backend: .init(
            snapshot: { nil },
            create: { throw NativeChatGPTConnectionError.unavailable },
            account: { _, _, _ in throw NativeChatGPTConnectionError.unavailable },
            signOut: { _, _ in XCTFail("Sign-in label must never sign out") }
        ), openBrowser: { _ in XCTFail("Sign-in label must never open consent"); return false })
        let window = host(NativeChatGPTSettingsSection(connections: connections),
                          title: "Disconnected ChatGPT settings", height: 380)
        defer { window.close() }
        _ = try await frame("Continue with ChatGPT", role: kAXButtonRole, in: window)
    }

    func testTerminalSettingsShowsOneShellSetupHeading() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let window = host(NativeTerminalSettingsView(), title: "Terminal settings heading", height: 400)
        defer { window.close() }

        _ = try await frame("Shell setup", in: window)
        XCTAssertEqual(try checkedAX("Shell setup") {
            try sidebarCleanupMatchingAX(windowTitle: window.title, label: "Shell setup")
        }.count, 1)
        XCTAssertFalse(try checkedAX("terminal radio buttons") {
            try sidebarCleanupMatchingAX(windowTitle: window.title, label: nil, role: kAXRadioButtonRole)
        }.isEmpty)
    }

    private func modelStore() -> NativeModelConnectionStore {
        NativeModelConnectionStore(preferences: PerChatMemoryPreferences(), vault: PerChatEmptyVault(),
            away: NativeAwayRouteState(readGateway: { nil }, readTailscale: { false }), initialConnections: [])
    }

    private func host<Content: View>(_ view: Content, title: String, height: CGFloat,
                                     width: CGFloat = 620,
                                     styleMask: NSWindow.StyleMask = [.titled, .resizable]) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height),
            styleMask: styleMask, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title + " " + UUID().uuidString
        window.contentView = NSHostingView(rootView: view)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func frame(_ label: String, role: String? = nil, in window: NSWindow) async throws -> CGRect {
        let deadline = ContinuousClock.now + .seconds(5)
        var match: AXUIElement?
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            match = try checkedAX(label) {
                try sidebarCleanupFindAX(windowTitle: window.title, label: label, role: role)
            }
            if match != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        let element = try XCTUnwrap(match, "Missing \(label) in \(window.title)")
        let origin = try sidebarCleanupAXPosition(element)
        var value: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value), .success)
        let sizeValue = try XCTUnwrap(value)
        var size = CGSize.zero
        XCTAssertEqual(CFGetTypeID(sizeValue), AXValueGetTypeID())
        XCTAssertTrue(AXValueGetValue(sizeValue as! AXValue, .cgSize, &size))
        return CGRect(origin: origin, size: size)
    }

    private func checkedAX<Value>(_ operation: String, _ body: () throws -> Value) throws -> Value {
        do {
            return try body()
        } catch {
            // XCTest can replace thrown errors with an InvalidTransition
            // diagnostic during teardown; retain the actual AX failure first.
            print("SETTINGS_LAYOUT_AX operation=\(operation) error=\(error)")
            if case let SidebarCleanupAXError.unavailable(status) = error {
                try hostedAppKitSkipIfAXUnavailable(status, test: self, operation: operation)
            }
            throw error
        }
    }
}

private struct ClaudeSettingsLayoutClient: NativeClaudeAccountConnecting {
    func readAccount() async throws -> NativeClaudeAccountSummary? {
        .init(authMethod: "claude.ai", subscriptionType: "pro")
    }

    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        XCTFail("Settings layout must never start a login")
        throw NativeClaudeAccountError.cancelled
    }

    func disconnect() async -> Bool { true }
    func disconnectState() async -> NativeRuntimeCleanupState { .settled }
}
