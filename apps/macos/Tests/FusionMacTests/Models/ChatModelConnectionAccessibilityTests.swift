import AppKit
import ApplicationServices
import FusionCore
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

/// The connection action must be an in-sheet AXPress target, not a transient native menu item.
@MainActor final class ChatModelConnectionAccessibilityTests: XCTestCase {
    func testChatGPTConnectionCanBeChosenThroughAXPress() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let route = ChatModelConnectionRouteFixture()
        let host = NSHostingView(rootView: ChatModelConnectionPanelFixture(route: route))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Chat model connection AX " + UUID().uuidString
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }

        func button(_ label: String) async throws -> AXUIElement? {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                _ = window.accessibilityChildren()
                if let found = try sidebarCleanupFindAX(windowTitle: window.title,
                    label: label, role: kAXButtonRole) { return found }
                try await Task.sleep(for: .milliseconds(25))
            }
            return nil
        }

        guard let disclosure = try await button("Connection for the next message") else {
            XCTFail("Connection selector must be a persistent in-sheet AXButton")
            return
        }
        XCTAssertEqual(AXUIElementPerformAction(disclosure, kAXPressAction as CFString), .success)
        guard let chatGPT = try await button("chat.connection.chatGPT") else {
            XCTFail("ChatGPT choice must be a persistent in-sheet AXButton")
            return
        }
        XCTAssertEqual(AXUIElementPerformAction(chatGPT, kAXPressAction as CFString), .success)
        XCTAssertEqual(route.provider, .codex)
        XCTAssertEqual(route.selected, .chatGPTRegistration(route.registration))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title,
            label: "chat.connection.chatGPT", role: kAXButtonRole),
            "Choosing the connection should collapse the in-sheet list")
    }
}

@MainActor @Observable private final class ChatModelConnectionRouteFixture {
    let registration = UUID()
    var provider: NativeLocalProviderKind = .ollama
    var selected: NativeCodexConnectionReference?
}

private struct ChatModelConnectionPanelFixture: View {
    @Bindable var route: ChatModelConnectionRouteFixture

    var body: some View {
        let presentation = ChatModelChooserPresentation(provider: route.provider, connection: nil,
            chosen: "", catalog: nil, loading: false, error: nil, connected: true,
            credentialPending: false, credentialFailed: false, unifiedChatGPT: true)
        ChatModelChooserPanel(provider: $route.provider,
            destinations: [.ollama: "Synthetic local connection", .codex: "Connected"],
            chosen: "", models: [], catalogIDs: [], presentation: presentation,
            canChoose: true, canRefresh: false, choose: { _ in }, refresh: {}, settings: {},
            chatGPTRegistrationID: route.registration, unifiedChatGPT: true,
            selectCodexConnection: { reference in
                route.selected = reference
                route.provider = .codex
            })
    }
}
