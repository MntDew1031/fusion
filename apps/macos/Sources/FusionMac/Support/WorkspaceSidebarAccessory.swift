import AppKit
import SwiftUI

/// A window-owned control in the native traffic-light group.
@MainActor
final class WorkspaceSidebarAccessory: NSTitlebarAccessoryViewController {
    static let toggleAccessibilityIdentifier = "fusion.workspace.nativeSidebarToggle"
    private var observers: [NSObjectProtocol] = []
    private var contentLayoutObservation: NSKeyValueObservation?
    private var visibility: Binding<NavigationSplitViewVisibility>?
    private var contentTopInset: Binding<CGFloat>?
    private var minimumTitlebarHeight: CGFloat = 0

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    static func install(in window: NSWindow, visibility: Binding<NavigationSplitViewVisibility>,
                        contentTopInset: Binding<CGFloat> = .constant(0),
                        minimumTitlebarHeight: CGFloat = 0) {
        let button = ToggleButton(visibility: visibility)
        if let accessory = window.titlebarAccessoryViewControllers.first(where: { $0 is Self }) as? Self,
           let host = accessory.view as? NSHostingView<ToggleButton> {
            accessory.visibility = visibility
            accessory.contentTopInset = contentTopInset
            accessory.minimumTitlebarHeight = minimumTitlebarHeight
            host.rootView = button
            accessory.updateContentTopInset(in: window)
            return
        }

        let accessory = WorkspaceSidebarAccessory()
        accessory.visibility = visibility
        accessory.contentTopInset = contentTopInset
        accessory.minimumTitlebarHeight = minimumTitlebarHeight
        let host = NSHostingView(rootView: button)
        host.frame.size = NSSize(width: Spectrum.Metric.railControl, height: Spectrum.Metric.control)
        accessory.view = host
        accessory.layoutAttribute = .left
        window.addTitlebarAccessoryViewController(accessory)
        accessory.contentLayoutObservation = window.observe(\.contentLayoutRect, options: [.new]) {
            [weak accessory, weak window] _, _ in
            DispatchQueue.main.async { [weak accessory, weak window] in
                guard let accessory, let window else { return }
                accessory.updateContentTopInset(in: window)
            }
        }
        accessory.observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main
        ) { [weak accessory, weak window] _ in
            DispatchQueue.main.async { [weak accessory, weak window] in
                guard let accessory, let window else { return }
                accessory.updateContentTopInset(in: window)
                guard let chrome = accessory.view.window, chrome !== window else { return }
                chrome.backgroundColor = Spectrum.nativeRail
            }
        })
        for name in [NSWindow.didExitFullScreenNotification, NSWindow.didResizeNotification] {
            accessory.observers.append(NotificationCenter.default.addObserver(forName: name, object: window,
                queue: .main) { [weak accessory, weak window] _ in
                DispatchQueue.main.async { [weak accessory, weak window] in
                    guard let accessory, let window else { return }
                    accessory.updateContentTopInset(in: window)
                }
            })
        }
        DispatchQueue.main.async { [weak accessory, weak window] in
            guard let accessory, let window else { return }
            accessory.updateContentTopInset(in: window)
        }
    }

    func setSidebarVisible(_ visible: Bool) {
        visibility?.wrappedValue = visible ? .all : .detailOnly
    }

    private func updateContentTopInset(in window: NSWindow) {
        guard let content = window.contentView else { return }
        let layout = content.convert(window.contentLayoutRect, from: nil)
        let covered = content.isFlipped
            ? layout.minY - content.bounds.minY
            : content.bounds.maxY - layout.maxY
        let nativeHeight = window.frame.height - window.contentLayoutRect.maxY
        let padding = window.styleMask.contains(.fullScreen) ? 0 : minimumTitlebarHeight - nativeHeight
        let inset = max(0, covered, padding)
        if contentTopInset?.wrappedValue != inset { contentTopInset?.wrappedValue = inset }
    }

    private struct ToggleButton: View {
        @Binding var visibility: NavigationSplitViewVisibility

        var body: some View {
            let isHidden = visibility == .detailOnly
            let title = isHidden ? "Show Sidebar" : "Hide Sidebar"
            Button(title, systemImage: "sidebar.left") {
                visibility = isHidden ? .all : .detailOnly
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .frame(width: Spectrum.Metric.railControl, height: Spectrum.Metric.control)
            .accessibilityLabel(title)
            .accessibilityIdentifier(WorkspaceSidebarAccessory.toggleAccessibilityIdentifier)
            .help(title)
        }
    }
}
