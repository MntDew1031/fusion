#if FUSION_VISUAL_QA_PROFILE
import AppKit
import FusionCore
import SwiftUI

/// Isolated visual QA capture driver for 78Y, 79A and 79C Linked phones states.
@MainActor
struct Native78YVisualEvidence: ViewModifier {
    @State private var attempted = false

    func body(content: Content) -> some View {
        content.task {
            let env = ProcessInfo.processInfo.environment
            let is78Y = env["FUSION_QA_78Y_CAPTURE"] == "1"
            let is79A = env["FUSION_QA_79A_CAPTURE"] == "1"
            let is79C = env["FUSION_QA_79C_CAPTURE"] == "1"
            guard !attempted, is78Y || is79A || is79C else { return }
            attempted = true
            do {
                try await captureAll(only79A: is79A && !is78Y, only79C: is79C && !is78Y && !is79A)
            } catch {
                FileHandle.standardError.write(Data("78Y/79A/79C visual QA failed: \(error)\n".utf8))
            }
        }
    }

    private func captureAll(only79A: Bool = false, only79C: Bool = false) async throws {
        let baseWindow = try await waitForWindow { $0.isVisible && !$0.isSheet }
        let appearance = baseWindow.effectiveAppearance
        let mode = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light"
        let now = Date()

        let twoPhones: [NativeDeviceLinkHost.Phone] = [
            .init(
                id: "phone-1",
                name: "iPhone",
                displayName: "iPhone",
                linkedAt: now.addingTimeInterval(-86_400 * 5),
                lastSeenAt: now.addingTimeInterval(-120),
                status: nil,
                connectionStatus: .online
            ),
            .init(
                id: "phone-2",
                name: "iPhone",
                displayName: "iPhone (2)",
                linkedAt: now.addingTimeInterval(-86_400 * 2),
                lastSeenAt: now.addingTimeInterval(-86_400),
                status: "Pairing needs repair",
                connectionStatus: .needsPairing
            ),
        ]

        if only79C {
            for (mode, appearanceName, scheme) in [("light", NSAppearance.Name.aqua, ColorScheme.light),
                                                    ("dark", NSAppearance.Name.darkAqua, ColorScheme.dark)] {
                guard let fixtureAppearance = NSAppearance(named: appearanceName) else {
                    throw CocoaError(.featureUnsupported)
                }
                try await captureSheet(name: "79c-needs-pairing-\(mode).png", phones: twoPhones,
                    confirmingPhoneID: nil, includeRaven: false, appearance: fixtureAppearance,
                    colorScheme: scheme, width: 720, height: 760)
                try await captureSheet(name: "79c-relinked-notice-\(mode).png", phones: [twoPhones[0]],
                    confirmingPhoneID: nil, relinkNotice: "Same phone, re-linked", includeRaven: false,
                    appearance: fixtureAppearance, colorScheme: scheme, width: 680, height: 760)
                try Data("ok\n".utf8).write(
                    to: NativeQAProfile.configuration.root.appendingPathComponent("linked-phones-79c-\(mode).done"),
                    options: .atomic
                )
            }
            return
        }

        if only79A {
            // 79A: red Forget confirm button + "Same phone, re-linked" notice
            try await captureSheet(
                name: "79a-forget-red-\(mode).png",
                phones: twoPhones,
                confirmingPhoneID: "phone-2",
                relinkNotice: nil,
                includeRaven: false,
                appearance: appearance,
                colorScheme: mode == "dark" ? .dark : .light,
                width: 820,
                height: 860
            )
            try await captureSheet(
                name: "79a-relinked-notice-\(mode).png",
                phones: [twoPhones[0]],
                confirmingPhoneID: nil,
                relinkNotice: "Same phone, re-linked",
                includeRaven: false,
                appearance: appearance,
                colorScheme: mode == "dark" ? .dark : .light,
                width: 680,
                height: 760
            )
            try Data("ok\n".utf8).write(
                to: NativeQAProfile.configuration.root.appendingPathComponent("linked-phones-79a-\(mode).done"),
                options: .atomic
            )
            return
        }

        // 1. Two phones (with same-name suffix, plain-word statuses, last seen) + Linked agents Forget
        try await captureSheet(
            name: "linked-phones-two-\(mode).png",
            phones: twoPhones,
            confirmingPhoneID: nil,
            includeRaven: true,
            appearance: appearance,
            colorScheme: mode == "dark" ? .dark : .light,
            width: 680,
            height: 920
        )

        // 2. Forget confirm popover grown from its button on iPhone (2)
        try await captureSheet(
            name: "linked-phones-forget-\(mode).png",
            phones: twoPhones,
            confirmingPhoneID: "phone-2",
            includeRaven: false,
            appearance: appearance,
            colorScheme: mode == "dark" ? .dark : .light,
            width: 820,
            height: 860
        )

        // 3. Empty state (no phones linked)
        try await captureSheet(
            name: "linked-phones-empty-\(mode).png",
            phones: [],
            confirmingPhoneID: nil,
            includeRaven: false,
            appearance: appearance,
            colorScheme: mode == "dark" ? .dark : .light,
            width: 680,
            height: 700
        )

        try Data("ok\n".utf8).write(
            to: NativeQAProfile.configuration.root.appendingPathComponent("linked-phones-78y-\(mode).done"),
            options: .atomic
        )
    }

    private func captureSheet(
        name: String,
        phones: [NativeDeviceLinkHost.Phone],
        confirmingPhoneID: String?,
        relinkNotice: String? = nil,
        includeRaven: Bool,
        appearance: NSAppearance,
        colorScheme: ColorScheme,
        width: CGFloat,
        height: CGFloat
    ) async throws {
        let host = NativeDeviceLinkHost.preview(isEnabled: true, phones: phones, relinkNotice: relinkNotice)
        let raven = NativeRavenController.preview(status: .online, showRaven: true)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Settings — Linked phones"
        window.appearance = appearance
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: Form {
                NativeLinkedPhonesSettingsView(
                    host: host,
                    canEnableLinking: true,
                    canOpenFolder: true,
                    initialConfirmingPhoneID: confirmingPhoneID
                )
                if includeRaven {
                    NativeLinkedAgentsSettingsView(controller: raven, canLinkRaven: true)
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: 660)
            .frame(maxWidth: .infinity, alignment: confirmingPhoneID != nil ? .leading : .center)
            .padding(.bottom, confirmingPhoneID != nil ? 120 : 0)
            .environment(\.fusionMotionDisabled, true)
            .preferredColorScheme(colorScheme)
        )
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(confirmingPhoneID != nil ? 550 : 350))
        try writeWindow(window, name: name)
        window.orderOut(nil)
    }

    private func waitForWindow(_ matches: (NSWindow) -> Bool) async throws -> NSWindow {
        for _ in 0..<80 {
            if let window = NSApp.windows.first(where: matches) { return window }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NSError(domain: "Native78YVisualEvidence", code: 1, userInfo: [NSLocalizedDescriptionKey: "No visible window"])
    }

    private func writeWindow(_ window: NSWindow, name: String) throws {
        guard let content = window.contentView else { return }
        let surface = content.superview ?? content
        surface.layoutSubtreeIfNeeded()
        surface.displayIfNeeded()
        let bounds = surface.bounds
        guard let bitmap = surface.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        surface.cacheDisplay(in: bounds, to: bitmap)

        // Composite any visible child popover content cleanly in points (using contentView
        // rather than the private _NSPopoverFrame avoids uninitialized corner pixels).
        let isDark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        for child in window.childWindows ?? [] where child.isVisible {
            guard let childContent = child.contentView else { continue }
            child.appearance = window.effectiveAppearance
            childContent.appearance = window.effectiveAppearance
            childContent.layoutSubtreeIfNeeded()
            childContent.displayIfNeeded()
            let contentRectInWindow = childContent.convert(childContent.bounds, to: nil)
            let contentRectInScreen = child.convertToScreen(contentRectInWindow)
            guard let childBitmap = childContent.bitmapImageRepForCachingDisplay(in: childContent.bounds),
                  let ctx = NSGraphicsContext(bitmapImageRep: bitmap) else { continue }
            window.effectiveAppearance.performAsCurrentDrawingAppearance {
                childContent.cacheDisplay(in: childContent.bounds, to: childBitmap)
            }
            let dest = NSRect(
                x: contentRectInScreen.origin.x - window.frame.origin.x,
                y: contentRectInScreen.origin.y - window.frame.origin.y,
                width: contentRectInScreen.width,
                height: contentRectInScreen.height
            )
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            let path = NSBezierPath(roundedRect: dest, xRadius: 10, yRadius: 10)
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.45 : 0.18)
            shadow.shadowBlurRadius = 16
            shadow.shadowOffset = NSSize(width: 0, height: -4)
            shadow.set()
            (isDark ? NSColor(srgbRed: 0.18, green: 0.18, blue: 0.18, alpha: 1) : NSColor.white).setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            path.addClip()
            childBitmap.draw(in: dest)
            NSGraphicsContext.restoreGraphicsState()

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            (isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.12)).setStroke()
            path.lineWidth = 0.75
            path.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }

        guard let data = bitmap.representation(using: .png, properties: [:]) else { return }
        let target = NativeQAProfile.configuration.root.appendingPathComponent(name)
        try data.write(to: target, options: .atomic)
    }
}
#endif
