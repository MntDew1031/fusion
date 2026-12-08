import AppKit
import SwiftUI

/// Observe one window without replacing Fusion's existing close delegate.
struct NativeMemoryGalaxyWindowObserver: NSViewRepresentable {
    let retire: @MainActor () -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView(retire: retire) }
    func updateNSView(_ view: ObserverView, context: Context) { view.retire = retire }
    static func dismantleNSView(_ view: ObserverView, coordinator: ()) { view.detach() }

    @MainActor final class ObserverView: NSView {
        var retire: @MainActor () -> Void
        private weak var observedWindow: NSWindow?
        private var token: NSObjectProtocol?
        private var retired = false

        init(retire: @escaping @MainActor () -> Void) {
            self.retire = retire
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !retired, observedWindow !== window else { return }
            if observedWindow != nil { detach(); return }
            guard let window else { return }
            observedWindow = window
            token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.detach() }
                }
        }

        func detach() {
            guard !retired else { return }
            retired = true
            retire()
            if let token { NotificationCenter.default.removeObserver(token); self.token = nil }
            observedWindow = nil
        }

        deinit { if let token { NotificationCenter.default.removeObserver(token) } }
    }
}
