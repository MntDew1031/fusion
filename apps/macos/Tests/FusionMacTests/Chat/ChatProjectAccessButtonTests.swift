import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class ChatProjectAccessButtonTests: XCTestCase {
    func testUnavailableAndDisconnectedComposerTitlesDoNotClaimSavedFullAccess() {
        for title in ["Folder unavailable", "Project disconnected", "Preparing access…", "Attached file only"] {
            XCTAssertEqual(ChatComposerAccessButtonLabel.displayedTitle(mode: .fullAccess, effectiveAccessTitle: title), title)
        }
        XCTAssertEqual(ChatComposerAccessButtonLabel.displayedTitle(mode: .fullAccess, effectiveAccessTitle: nil), "Full access")
        XCTAssertEqual(ChatComposerAccessButtonLabel.displayedTitle(mode: .askForApproval, effectiveAccessTitle: nil), "Ask for approval")
    }

    /// The actual Menu must retain its label's hit area, not only render a label fixture.
    func testOnlyActiveUnreviewedEditingUsesWarningStyle() {
        let commands = NativeChatProjectToolPresentation.claudeReviewedCommands
        XCTAssertTrue(commands.warnsAboutAutomaticEdits(enabled: true, allowsEditing: true, approvalMode: .approveForMe))
        XCTAssertTrue(commands.warnsAboutAutomaticEdits(enabled: true, allowsEditing: true, approvalMode: .fullAccess))
        XCTAssertFalse(commands.warnsAboutAutomaticEdits(enabled: true, allowsEditing: true, approvalMode: .askForApproval))
        XCTAssertFalse(commands.warnsAboutAutomaticEdits(enabled: true, allowsEditing: false, approvalMode: .fullAccess))
        XCTAssertFalse(commands.warnsAboutAutomaticEdits(enabled: false, allowsEditing: true, approvalMode: .fullAccess))
        XCTAssertFalse(NativeChatProjectToolPresentation.claudeReadOnly.warnsAboutAutomaticEdits(
            enabled: true, allowsEditing: true, approvalMode: .fullAccess))
    }

    func testPermissionButtonFitsNarrowAndWidePanesWithoutChangingItsMeaning() async throws {
        let captureRoot = ProcessInfo.processInfo.environment["FUSION_PERMISSION_CAPTURES"].map { URL(fileURLWithPath: $0).standardizedFileURL }
        if let captureRoot {
            guard DisposableTestRoot.isCapturePath(captureRoot.path, prefix: "fusion-permission-button-") else {
                return XCTFail("Captures require a dedicated disposable permission fixture")
            }
            try FileManager.default.createDirectory(at: captureRoot, withIntermediateDirectories: true)
        }
        _ = NSApplication.shared
        let states: [(String, ChatProjectAccessPresentation, Bool)] = [
            ("approve", .init(projectName: "Synthetic project", matches: true, enabled: true, preparing: false,
                hasFileContext: false, effectiveAccessLabel: "Approve for me · edits and commands"), true),
            ("ask", .init(projectName: "Synthetic project", matches: true, enabled: true, preparing: false,
                hasFileContext: false, effectiveAccessLabel: "Ask · edits and commands"), true),
            ("none", .init(projectName: nil, matches: true, enabled: false, preparing: false,
                hasFileContext: false, effectiveAccessLabel: ""), false),
            ("mismatch", .init(projectName: "Other", matches: false, enabled: false, preparing: false,
                hasFileContext: false, effectiveAccessLabel: ""), false),
        ]
        for width in [CGFloat(260), 600] {
            for scheme in [ColorScheme.dark, .light] {
                for (name, presentation, enabled) in states {
                    let mode: NativeAgentApprovalMode = name == "approve" ? .approveForMe : .askForApproval
                    let control = Button {} label: {
                        ChatComposerAccessButtonLabel(mode: mode,
                            connectedProjectName: enabled ? "Synthetic project" : nil,
                            warnsAboutAutomaticEdits: name == "approve")
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(presentation.detail)
                    .help(presentation.detail)
                    let measurement = NSHostingView(rootView: control.font(.caption))
                    measurement.layoutSubtreeIfNeeded()
                    XCTAssertGreaterThanOrEqual(measurement.fittingSize.height, 28,
                        "Merged access button must preserve the full pill hit target for \(name)")
                    let host = NSHostingView(rootView: control
                        .font(.caption).padding(8).frame(width: width, height: 50, alignment: .leading)
                        .background(Spectrum.surface).environment(\.colorScheme, scheme))
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 50),
                        styleMask: [.borderless], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                    window.contentView = host
                    defer { window.close() }
                    try await Task.sleep(for: .milliseconds(50))
                    host.layoutSubtreeIfNeeded()
                    XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
                    XCTAssertEqual(host.fittingSize.height, 50, accuracy: 1)
                    if let captureRoot {
                        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: image)
                        try XCTUnwrap(image.representation(using: .png, properties: [:]))
                            .write(to: captureRoot.appendingPathComponent("\(name)-\(Int(width))-\(scheme == .dark ? "dark" : "light").png"))
                    }
                }
            }
        }
    }

    func testMergedControlAndProjectPopoverFitNarrowComposer() {
        _ = NSApplication.shared
        for projectName in [nil, "A very long synthetic project folder name that must yield to the approval mode"] {
            let label = ChatComposerAccessButtonLabel(mode: .approveForMe,
                connectedProjectName: projectName, warnsAboutAutomaticEdits: false)
            let host = NSHostingView(rootView: label.frame(width: 220, alignment: .leading))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 220, accuracy: 1)
            XCTAssertGreaterThanOrEqual(host.fittingSize.height, 28)
        }
        let popover = ChatComposerAccessPopover(mode: .fullAccess, modesEnabled: true,
            projectName: "Synthetic project",
            onSelect: { _ in }) {
            Button("Change Project Folder…") {}
            Button("Disconnect") {}
        }
        let host = NSHostingView(rootView: popover)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.width, 400, accuracy: 1)
        XCTAssertGreaterThan(host.fittingSize.height, 200)
    }

    func testProjectPopoverShowsOnlyFolderNameWithoutAccessLevelText() {
        let presentation = ChatComposerAccessPopoverPresentation(projectName: "test")
        XCTAssertEqual(presentation.folderName, "test")
        XCTAssertEqual(presentation.visibleLines, ["test"])
        XCTAssertFalse(presentation.visibleLines.joined().contains("Project tools limited"))
    }

}
