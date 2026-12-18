#if FUSION_VISUAL_QA_PROFILE
import AppKit
import FusionCore
import SwiftUI

/// Isolated visual QA capture driver for 78W (Raven sidebar entry, pairing sheet states, and Raven chat).
@MainActor
struct Native78WVisualEvidence: ViewModifier {
    let workspace: WorkspaceStore
    let controller: NativeRavenController
    @State private var attempted = false

    func body(content: Content) -> some View {
        content.task {
            guard !attempted, ProcessInfo.processInfo.environment["FUSION_QA_78W_CAPTURE"] == "1" else { return }
            attempted = true
            do {
                try await captureAll()
            } catch {
                FileHandle.standardError.write(Data("78W visual QA failed: \(error)\n".utf8))
            }
        }
    }

    private func captureAll() async throws {
        let window = try await waitForWindow { $0.isVisible && !$0.isSheet }
        window.setContentSize(NSSize(width: 1200, height: 760))
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(500))

        let appearance = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light"
        let models: [NativeDeviceLinkBody.Model] = [
            .init(id: "stub-fast", name: "Stub Fast", provider: "stub"),
            .init(id: "stub-deep", name: "Stub Deep", provider: "stub"),
        ]
        let sampleOffer = NativeDeviceLinkOffer(
            linkID: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            accountBinding: "fdla1_" + String(repeating: "A", count: 43),
            expiresAt: Date().addingTimeInterval(240)
        )

        // 1. Sidebar row states: online, offline, paused (unselected, main workspace visible)
        workspace.isRavenSelected = false
        for (name, status) in [
            ("online", NativeRavenController.PresenceStatus.online),
            ("offline", .offline),
            ("paused", .paused),
        ] {
            controller.applyPreview(status: status, models: models, showRaven: true)
            try await Task.sleep(for: .milliseconds(300))
            try writeWindow(window, name: "raven-sidebar-\(name)-\(appearance).png")
        }

        // 2. Raven chat with approval card & model chip (sidebar row selected + paused)
        let approvalMessages: [NativeRavenController.Message] = [
            .init(id: "user:1", text: "Check the workspace status and run the synthetic probe.", kind: .user),
            .init(id: "reply:1", text: "I inspected the workspace index. Before running the synthetic probe script, please approve the action below.", kind: .reply(isStreaming: false)),
            .init(id: "approval:ap1", text: "Run `echo synthetic-raven-probe` in Raven Workspace", kind: .approval(id: "ap1", deadline: Date().addingTimeInterval(120), result: nil)),
        ]
        controller.applyPreview(status: .paused, messages: approvalMessages, models: models, selectedModelID: "stub-fast", showRaven: true)
        workspace.selectRaven()
        try await Task.sleep(for: .milliseconds(350))
        try writeWindow(window, name: "raven-chat-approval-\(appearance).png")

        // 3. Raven chat thinking state
        let thinkingMessages: [NativeRavenController.Message] = [
            .init(id: "user:2", text: "Summarize the latest synthetic run log.", kind: .user),
        ]
        controller.applyPreview(status: .online, messages: thinkingMessages, models: models, selectedModelID: "stub-deep", isThinking: true, showRaven: true)
        try await Task.sleep(for: .milliseconds(300))
        try writeWindow(window, name: "raven-chat-thinking-\(appearance).png")

        // 4. Link Raven sheet states in an isolated window matching the sheet width
        let sheetStates: [(String, NativeRavenController.PairingState, CGFloat)] = [
            ("entering", .entering(offers: [sampleOffer], isLoadingOffers: false), 320),
            ("comparing", .comparing(words: ["amberacorn", "briskbay", "calmcloud", "dawndune"], offerID: sampleOffer.linkID, expiresAt: Date().addingTimeInterval(165)), 310),
            ("waiting", .waitingForRaven(offerID: sampleOffer.linkID, expiresAt: Date().addingTimeInterval(140)), 240),
            ("linked", .linked, 230),
            ("failed", .failed(.expired), 235),
        ]
        for (name, state, height) in sheetStates {
            let sheetController = NativeRavenController.preview(pairingState: state)
            let sheetWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 440, height: height),
                styleMask: [.titled, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            sheetWindow.titleVisibility = .hidden
            sheetWindow.titlebarAppearsTransparent = true
            sheetWindow.appearance = window.effectiveAppearance
            sheetWindow.isReleasedWhenClosed = false
            sheetWindow.contentView = NSHostingView(
                rootView: NativeRavenPairingSheet(controller: sheetController)
                    .environment(\.fusionMotionDisabled, true)
                    .preferredColorScheme(appearance == "dark" ? .dark : .light)
            )
            sheetWindow.center()
            sheetWindow.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(250))
            try writeWindow(sheetWindow, name: "raven-link-\(name)-\(appearance).png")
            sheetWindow.orderOut(nil)
        }

        try Data("ok\n".utf8).write(
            to: NativeQAProfile.configuration.root.appendingPathComponent("raven-78w-\(appearance).done"),
            options: .atomic
        )
    }

    private func waitForWindow(_ matches: (NSWindow) -> Bool) async throws -> NSWindow {
        for _ in 0..<80 {
            if let window = NSApp.windows.first(where: matches) { return window }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NSError(domain: "Native78WVisualEvidence", code: 1, userInfo: [NSLocalizedDescriptionKey: "No visible window"])
    }

    private func writeWindow(_ window: NSWindow, name: String) throws {
        guard let content = window.contentView else { return }
        let surface = content.superview ?? content
        surface.layoutSubtreeIfNeeded()
        surface.displayIfNeeded()
        let bounds = surface.bounds
        guard let bitmap = surface.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        surface.cacheDisplay(in: bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return }
        let target = NativeQAProfile.configuration.root.appendingPathComponent(name)
        try data.write(to: target, options: .atomic)
    }
}
#endif
