import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class Native74CApprovalWordingTests: XCTestCase {
    private let expectedAsk = "Review file changes and project-writing commands; read-only commands run without a question"
    private let expectedApprove = "Project files can change or be deleted without asking. Undo a saved deletion from the chat. Fusion asks when it can’t save an undo copy."
    private let expectedFull = "Full computer access (elevated risk)"

    func testAskSummaryDisclosesAutomaticEditsAndRetainedReviews() {
        XCTAssertEqual(NativeAgentApprovalMode.askForApproval.summary, expectedAsk)
        XCTAssertEqual(NativeAgentApprovalMode.approveForMe.summary, expectedApprove)
        XCTAssertEqual(NativeAgentApprovalMode.fullAccess.summary, expectedFull)
        // Existing review histories still use the legacy policy values.
        XCTAssertTrue(NativeAgentApprovalMode.askForApproval.requiresApproval(for: .fileMutation))
        XCTAssertTrue(NativeAgentApprovalMode.askForApproval.requiresApproval(for: .externalDocker))
        XCTAssertTrue(NativeAgentApprovalMode.requiresScopedMutationReview(paths: ["project/.env"]))
        XCTAssertFalse(NativeAgentApprovalMode.requiresScopedMutationReview(paths: ["project/README.md"]))
        let command = NativeAgentCommandReview(id: UUID(), command: "cat README.md",
            projectRootPath: "/private/tmp/synthetic-project", workingDirectory: ".", timeoutSeconds: 30)
        XCTAssertTrue(command.requiresApproval(mode: .askForApproval, sandboxVerified: false))
        XCTAssertFalse(command.requiresApproval(mode: .askForApproval, sandboxVerified: true))
    }

    func testProductionApprovalPickerShowsTruthfulAskInLightAndDark() async throws {
        let captureRoot = try ProcessInfo.processInfo.environment["FUSION_74C_APPROVAL_CAPTURES"].map { path in
            try XCTUnwrap(DisposableTestRoot.isCapturePath(path, prefix: "fusion-74c-approval-")
                ? URL(fileURLWithPath: path, isDirectory: true) : nil,
                "Use a fresh physical fusion-74c-approval-UUID directory for 0.1 captures")
        }
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            let view = NativeAgentApprovalPicker(mode: .askForApproval, fullAccessAvailable: true) { _ in
                XCTFail("Wording inspection must not change approval policy")
            }
            .padding(20)
            .frame(width: 400, height: 580)
            .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
            .environment(\.appearsActive, true)
            let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 400, height: 580),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Fusion approval wording 74C \(UUID().uuidString)"
            window.appearance = NSAppearance(named: appearance)
            let host = NSHostingView(rootView: view)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }
            host.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            try await Task.sleep(for: .milliseconds(150))

            let elements = try sidebarCleanupMatchingAX(window: window, label: nil)
            let text = elements.flatMap { element in
                [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap { attribute -> String? in
                    var value: CFTypeRef?
                    _ = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
                    return value as? String
                }
            }.joined(separator: "\n")
            XCTAssertTrue(text.contains(expectedAsk), "Visible Ask description differs from the requested copy: \(text)")
            XCTAssertTrue(text.contains(expectedApprove), "Visible Approve for me description differs from the requested copy")
            XCTAssertTrue(text.contains(expectedFull), "Visible Full access description differs from the requested copy")
            XCTAssertTrue(text.contains("Folder grants, macOS protections and tool limits apply in every mode."))
            if let captureRoot {
                let size = host.bounds.size
                let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
                    pixelsWide: max(1, Int(size.width * 0.1)), pixelsHigh: max(1, Int(size.height * 0.1)),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                bitmap.size = size
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let theme = appearance == .darkAqua ? "dark" : "light"
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: captureRoot.appendingPathComponent("approval-\(theme)-0.1.png"), options: .withoutOverwriting)
            }
        }
    }
}
