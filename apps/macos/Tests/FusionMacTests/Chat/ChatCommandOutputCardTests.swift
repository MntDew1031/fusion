import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class ChatCommandOutputCardTests: XCTestCase {
    func testRunningOutputStaysOpenAndFoldsForCompletedAndFailedCommands() async throws {
        _ = NSApplication.shared
        for status in [NativeAgentCommandOutputStatus.completed, .failed] {
            let state = CardState(status: .running)
            let (window, host) = hostCard(state)
            defer { window.close() }
            try await settle(host)
            XCTAssertEqual(visibleOutput(host), CardState.output, "Running output starts expanded")

            state.cleanupPending = true
            try await settle(host)
            state.status = status
            try await settle(host)
            XCTAssertNil(visibleOutput(host), "Finished output folds even when cleanup is pending")
        }
    }

    func testFinishedOutputCanBeExpandedFromItsHeader() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let (window, host) = hostCard(CardState(status: .completed))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        try await settle(host)
        XCTAssertNil(visibleOutput(host))
        let disclosure = try XCTUnwrap(sidebarCleanupFindAX(windowTitle: window.title, label: nil,
            role: kAXDisclosureTriangleRole))
        let pressed = AXUIElementPerformAction(disclosure, kAXPressAction as CFString)
        if pressed != .success {
            XCTAssertEqual(AXUIElementSetAttributeValue(disclosure, kAXExpandedAttribute as CFString, kCFBooleanTrue),
                .success)
        }
        try await settle(host)
        XCTAssertEqual(visibleOutput(host), CardState.output)
    }

    func testLatestCommandCardShowsTheSameSafeTextAsSavedReceipts() async throws {
        _ = NSApplication.shared
        let cases = [
            ("plain output\nsecond line", "plain output\nsecond line"),
            ("before\u{001B}[31m\u{202E}after", "before[31mafter"),
            ("\u{001B}\u{202E}", ""),
        ]

        for (index, (raw, expected)) in cases.enumerated() {
            let card = ChatCommandOutputCard(output: raw, status: .running, cleanupPending: false)
            XCTAssertEqual(card.output, raw)
            XCTAssertEqual(card.displayedOutput, expected)

            let host = NSHostingView(rootView: card.frame(width: 480, height: 240))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 240),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            try capture(host, name: "command-output-\(index)")

            if expected.isEmpty {
                XCTAssertNil(visibleOutput(host), "Control-only output should use the empty display fallback")
            } else {
                XCTAssertEqual(visibleOutput(host), expected)
            }
        }
    }

    private func hostCard(_ state: CardState) -> (NSWindow, NSHostingView<CardHarness>) {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 480, height: 240),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Command output fixture \(UUID())"
        let host = NSHostingView(rootView: CardHarness(state: state))
        window.contentView = host
        return (window, host)
    }

    private func settle(_ host: NSView) async throws {
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
    }

    private func visibleOutput(_ host: NSView) -> String? {
        descendants(host).compactMap { $0 as? NSTextView }
            .first { $0.accessibilityLabel() == "Latest session command output" }?.string
    }

    private func capture(_ view: NSView, name: String) throws {
        guard let root = ProcessInfo.processInfo.environment["FUSION_COMMAND_CARD_CAPTURES"] else { return }
        guard DisposableTestRoot.isCapturePath(root, prefix: "fusion-command-card-") else {
            return XCTFail("Capture destination must be a disposable command-card fixture")
        }
        let directory = URL(fileURLWithPath: root, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        try XCTUnwrap(image.representation(using: .png, properties: [:]))
            .write(to: directory.appendingPathComponent("\(name).png"))
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }
}

@MainActor @Observable private final class CardState {
    static let output = "First command line\nSecond command line"
    var status: NativeAgentCommandOutputStatus
    var cleanupPending = false

    init(status: NativeAgentCommandOutputStatus) { self.status = status }
}

private struct CardHarness: View {
    let state: CardState

    var body: some View {
        ChatCommandOutputCard(output: CardState.output, status: state.status, cleanupPending: state.cleanupPending)
            .frame(width: 480, height: 240)
    }
}
