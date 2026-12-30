import Foundation
import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

final class ChatReviewedCodeBlockTests: XCTestCase {
    @MainActor
    func testReviewChangesNeedsAnEligibleProjectTarget() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        func showsReview(_ source: String, copyLabel: String) async throws -> Bool {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.title = "Review code fixture \(UUID())"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ChatMessageContentView(source: source,
                isStreaming: false, reviewCode: { _ in }))
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }
            let deadline = ContinuousClock.now + .seconds(3)
            var codeVisible = false
            repeat {
                window.contentView?.layoutSubtreeIfNeeded()
                codeVisible = try sidebarCleanupFindAX(window: window, label: copyLabel, role: kAXButtonRole) != nil
                if codeVisible { break }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            XCTAssertTrue(codeVisible, "The code card must be present before evaluating its actions")
            return try sidebarCleanupFindAX(window: window,
                label: "chat.code.apply", role: kAXButtonRole) != nil
        }
        let outputReview = try await showsReview("```\n10\n```", copyLabel: "Copy code")
        let fileReview = try await showsReview("```swift path=src/main.swift\nlet count = 10\n```",
            copyLabel: "Copy SWIFT code")
        XCTAssertFalse(outputReview)
        XCTAssertTrue(fileReview)
    }

    @MainActor
    func testActionsAreGatedUntilTheWholeReplyCompletes() {
        let code = "```sh\necho fixture\n```"
        XCTAssertFalse(ChatMessageContentView(source: code, isStreaming: true).permitsCodeActions)
        XCTAssertFalse(ChatMessageContentView(source: String(repeating: code, count: 8_192),
            isStreaming: true).permitsCodeActions)
        XCTAssertTrue(ChatMessageContentView(source: code, isStreaming: false).permitsCodeActions)
    }

    func testPlainOutputDoesNotOfferAReviewEvenWhenAnEditorSelectionExists() {
        for language in [nil, "text", "OUTPUT", "console", "terminal"] {
            XCTAssertFalse(ChatReviewedCodeBlock.isEligible(language: language, path: nil, hasEditorSelection: true))
        }
        XCTAssertFalse(ChatReviewedCodeBlock.isEligible(language: "swift", path: nil, hasEditorSelection: false))
        XCTAssertTrue(ChatReviewedCodeBlock.isEligible(language: "swift", path: nil, hasEditorSelection: true))
        XCTAssertTrue(ChatReviewedCodeBlock.isEligible(language: "text", path: "docs/sample.txt", hasEditorSelection: false))
    }

    func testExplicitFenceAndImmediatelyPrecedingPathSurviveParsing() {
        let document = ChatMarkdownParser.parse("""
        ```swift path=src/main.swift
        print("fixture")
        ```
        Replace `docs/guide.md`:
        ```markdown
        Fixture
        ```
        """)
        XCTAssertEqual(document.codePaths, [0: "src/main.swift", 2: "docs/guide.md"])
        XCTAssertEqual(document.blocks[0], .code(language: "swift", content: "print(\"fixture\")"))
    }

    func testUnsafePathsNeverPrefill() {
        for path in ["/etc/passwd", "../outside", "dir/../outside", ".git/config", "src/.Git/config",
                     "dir\\outside", "dir//file", "dir/./file"] {
            XCTAssertNil(ChatReviewedCodeBlock.fence("swift path=" + path).path, path)
            XCTAssertNil(ChatReviewedCodeBlock.precedingPath("Replace `\(path)`:"), path)
        }
    }

    func testPickerDoesNotAcceptSiblingsOrRootItself() throws {
        let root = URL(fileURLWithPath: "/fixture/approved", isDirectory: true)
        let inside = root.appendingPathComponent("src/main.swift")
        XCTAssertEqual(try ChatReviewedCodeBlock.pickedPath(inside, root: root).checkpointDisplayPath, "src/main.swift")
        for path in ["/fixture/approved", "/fixture/approved-other/file", "/outside/file", "/fixture/approved/.git/index"] {
            XCTAssertThrowsError(try ChatReviewedCodeBlock.pickedPath(URL(fileURLWithPath: path), root: root), path)
        }
    }
}
