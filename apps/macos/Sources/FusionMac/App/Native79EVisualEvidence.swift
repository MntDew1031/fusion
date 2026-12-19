#if FUSION_VISUAL_QA_PROFILE
import AppKit
import SwiftUI

/// Synthetic account Raven states captured only in the isolated QA profile.
@MainActor
struct Native79EVisualEvidence: ViewModifier {
    let workspace: WorkspaceStore
    let controller: NativeAccountRavenController
    @State private var attempted = false

    static var captureAppearance: NativeAppearance? {
        guard let name = ProcessInfo.processInfo.environment["FUSION_QA_79E_CAPTURE"],
              let appearance = NativeAppearance(rawValue: name), appearance != .system else { return nil }
        return appearance
    }

    func body(content: Content) -> some View {
        content.task {
            guard !attempted, let appearance = Self.captureAppearance else { return }
            attempted = true
            do { try await capture(appearance) }
            catch { FileHandle.standardError.write(Data("79E visual QA failed: \(error)\n".utf8)) }
        }
    }

    private func capture(_ appearance: NativeAppearance) async throws {
        let window = try await waitForWindow()
        let name = appearance.rawValue
        let appearanceName: NSAppearance.Name = appearance == .light ? .aqua : .darkAqua
        NSApp.appearance = NSAppearance(named: appearanceName)
        window.appearance = NSApp.appearance
        window.setContentSize(NSSize(width: 1200, height: 760))
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        workspace.isRavenSelected = false
        controller.applyPreview(.online)
        try await settle()
        guard window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == appearanceName else {
            throw CaptureFailure.incorrectAppearance
        }
        try writeWindow(window, name: "account-raven-sidebar-online-\(name).png")

        controller.applyPreview(.offline)
        try await settle()
        try writeWindow(window, name: "account-raven-sidebar-offline-\(name).png")

        controller.applyPreview(.approval)
        workspace.selectRaven()
        try await settle()
        try writeWindow(window, name: "account-raven-chat-approval-\(name).png")
        try Data("ok\n".utf8).write(
            to: NativeQAProfile.configuration.root.appendingPathComponent("raven-79e-\(name).done"),
            options: .atomic
        )
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(350)) }

    private func waitForWindow() async throws -> NSWindow {
        for _ in 0..<80 {
            if let window = NSApp.windows.first(where: { $0.isVisible && !$0.isSheet }) { return window }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CaptureFailure.noWindow
    }

    private func writeWindow(_ window: NSWindow, name: String) throws {
        guard let content = window.contentView else { throw CaptureFailure.noWindow }
        let surface = content.superview ?? content
        surface.layoutSubtreeIfNeeded()
        surface.displayIfNeeded()
        let bounds = surface.bounds
        guard let bitmap = surface.bitmapImageRepForCachingDisplay(in: bounds) else { throw CaptureFailure.bitmap }
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            surface.cacheDisplay(in: bounds, to: bitmap)
        }
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CaptureFailure.bitmap }
        try data.write(to: NativeQAProfile.configuration.root.appendingPathComponent(name), options: .atomic)
    }

    private enum CaptureFailure: Error { case noWindow, incorrectAppearance, bitmap }
}
#endif
