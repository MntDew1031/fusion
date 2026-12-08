import AppKit
import ApplicationServices
import Foundation
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeUnifiedChatGPTSettingsTests: XCTestCase {
    func testModelsSettingsShowsOneChatGPTSectionAndOneConnectAction() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let owned = FakeAccountClient(existing: true)
        let registration = UUID()
        let connections = NativeChatGPTConnectionStore(backend: .init(
            snapshot: { .init(hostID: "urn:uuid:" + UUID().uuidString.lowercased(), entry: .init(id: registration, status: .active)) },
            create: { throw NativeChatGPTConnectionError.unavailable },
            account: { _, _, _ in owned },
            signOut: { _, _ in XCTFail("Inspecting Settings must not sign out") }
        ), openBrowser: { _ in XCTFail("Inspecting Settings must not open consent"); return false })
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let modelStore = NativeModelConnectionStore(
            preferences: PerChatMemoryPreferences(), vault: SettingsFixtureVault())
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let view = NSHostingView(rootView: ModelsSettingsView()
            .environment(modelStore).environment(codex).environment(claude)
            .environment(\.chatGPTConnections, connections).frame(width: 700, height: 900))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 900),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Unified ChatGPT settings " + UUID().uuidString
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        let deadline = ContinuousClock.now + .seconds(5)
        var connect: AXUIElement?
        repeat {
            view.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            connect = try sidebarCleanupFindAX(windowTitle: window.title, label: "Continue with ChatGPT", role: kAXButtonRole)
            if connect != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        XCTAssertNotNil(connect)
        XCTAssertEqual(try sidebarCleanupMatchingAX(windowTitle: window.title,
                                                    label: "Continue with ChatGPT", role: kAXButtonRole).count, 1)
        XCTAssertEqual(try sidebarCleanupMatchingAX(windowTitle: window.title,
                                                    label: "chatGPT.connect", role: kAXButtonRole).count, 1)
        XCTAssertNotNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "ChatGPT"))
        XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "Connect Codex", role: kAXButtonRole))
        XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "ChatGPT in Fusion"))
        XCTAssertNotNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "Not connected"))
        connections.restoreOnce()
        let connectedDeadline = ContinuousClock.now + .seconds(5)
        var disconnect: AXUIElement?
        repeat {
            view.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            disconnect = try sidebarCleanupFindAX(windowTitle: window.title, label: "Disconnect", role: kAXButtonRole)
            if disconnect != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < connectedDeadline
        XCTAssertNotNil(disconnect)
        XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title,
                                               label: "Continue with ChatGPT", role: kAXButtonRole))
        XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title,
                                               label: "chatGPT.connect", role: kAXButtonRole))
        XCTAssertNotNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "Available ChatGPT models"))
        await connections.cancelSignIn()
    }
}

private struct SettingsFixtureVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}
