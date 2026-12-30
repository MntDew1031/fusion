import AppKit
import ApplicationServices
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeTrashReviewViewTests: XCTestCase {
    func testHostedFolderReviewShowsEveryNameCompleteContentsAndSeparateDeleteActions() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let text = "First line\nSecond line 🌱\n"
        let binary = Data([0, 1, 255, 127]).base64EncodedString()
        let deletion = NativeAgentDeleteReview(entries: [
            .init(path: "notes", isDirectory: true, byteCount: 0, content: nil, contentEncoding: nil),
            .init(path: "notes/a.txt", isDirectory: false, byteCount: text.utf8.count,
                  content: text, contentEncoding: .utf8),
            .init(path: "notes/raw.bin", isDirectory: false, byteCount: 4,
                  content: binary, contentEncoding: .base64)
        ], scopeDigest: String(repeating: "a", count: 64))
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(),
            grantID: UUID().uuidString.lowercased(), toolName: "trashPath", arguments: .init(path: "notes"))
        let review = try NativeAgentMutationReview(call: call, oldText: nil, sourceIdentity: nil,
            proposedText: nil, deleteReview: deletion)
        var decisions: [Bool] = []
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: NativeAgentMutationReviewView(
            review: review, decide: { decisions.append($0) }, stop: {}))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }

        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if try sidebarCleanupFindAX(window: window, label: "Apply deletion", role: kAXButtonRole) != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        for label in ["Move to Trash", "2 files and 1 folder will move to Trash.",
                      "notes", "notes/a.txt", "notes/raw.bin", "Complete contents of notes/a.txt",
                      "Complete Base64 bytes of notes/raw.bin"] {
            XCTAssertNotNil(try sidebarCleanupFindAX(window: window, label: label), label)
        }
        for (label, expected) in [("Complete contents of notes/a.txt", text),
                                  ("Complete Base64 bytes of notes/raw.bin", binary)] {
            let element = try XCTUnwrap(sidebarCleanupFindAX(window: window, label: label))
            var value: CFTypeRef?
            XCTAssertEqual(AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value), .success)
            XCTAssertEqual(value as? String, expected)
        }
        XCTAssertNil(try sidebarCleanupFindAX(window: window, label: "Choose parts", role: kAXButtonRole))
        XCTAssertNil(try sidebarCleanupFindAX(window: window, label: "Apply change", role: kAXButtonRole))
        let decline = try XCTUnwrap(sidebarCleanupFindAX(window: window,
            label: "Decline deletion", role: kAXButtonRole))
        XCTAssertEqual(AXUIElementPerformAction(decline, kAXPressAction as CFString), .success)
        XCTAssertEqual(decisions, [false])
        let apply = try XCTUnwrap(sidebarCleanupFindAX(window: window,
            label: "Apply deletion", role: kAXButtonRole))
        XCTAssertEqual(AXUIElementPerformAction(apply, kAXPressAction as CFString), .success)
        XCTAssertEqual(decisions, [false, true])
    }
}
