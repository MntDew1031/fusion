import AppKit
#if FUSION_OFFLINE_QA_PROFILE
import OSLog
#endif
import ObjectiveC
import SwiftUI

/// A single current native attachment. Its owner lease survives representable
/// reconstruction, but never a different window or replacement workspace.
@MainActor
struct NativeWindowCloseAttachment {
    let ownerID: ObjectIdentifier
    let ownerLeaseID: UUID
    let isCurrent: @MainActor () -> Bool
    let compositionIsClear: @MainActor () -> Bool
    let retry: @MainActor () -> Void
    let currentWindow: @MainActor () -> NSWindow?

    fileprivate init(ownerID: ObjectIdentifier, ownerLeaseID: UUID,
                     isCurrent: @escaping @MainActor () -> Bool,
                     compositionIsClear: @escaping @MainActor () -> Bool,
                     retry: @escaping @MainActor () -> Void,
                     currentWindow: @escaping @MainActor () -> NSWindow?) {
        self.ownerID = ownerID; self.ownerLeaseID = ownerLeaseID
        self.isCurrent = isCurrent; self.compositionIsClear = compositionIsClear; self.retry = retry
        self.currentWindow = currentWindow
    }
}

/// A per-native-window close boundary. Its delegate proxy is retained by that
/// window, not a disposable SwiftUI host; disappearing views never remove it.
struct NativeProjectWindowLifecycle: NSViewRepresentable {
    let ownerID: ObjectIdentifier
    var onShouldClose: @MainActor (NativeWindowCloseAttachment) -> Bool = { _ in true }
    let onClose: @MainActor () -> Void
    var onAttachWindow: @MainActor (NSWindow) -> Void = { _ in }
    var onAttach: @MainActor (NativeWindowCloseAttachment) -> Void = { _ in }

    func makeNSView(context: Context) -> ObserverView {
        ObserverView(ownerID: ownerID, onShouldClose: onShouldClose, onClose: onClose, onAttach: onAttach, onAttachWindow: onAttachWindow)
    }
    func updateNSView(_ view: ObserverView, context: Context) {
        view.update(ownerID: ownerID, onShouldClose: onShouldClose, onClose: onClose, onAttach: onAttach, onAttachWindow: onAttachWindow)
    }
    static func dismantleNSView(_ view: ObserverView, coordinator: ()) {
        // The native window can outlive a representable reconstruction. Only
        // actual windowWillClose removes protection and releases its callbacks.
    }

    @MainActor
    final class ObserverView: NSView {
        private static var lastOrder: UInt64 = 0
        private let order: UInt64?
        private var ownerID: ObjectIdentifier
        private var shouldClose: @MainActor (NativeWindowCloseAttachment) -> Bool
        private var didClose: @MainActor () -> Void
        private var attachedWindow: @MainActor (NSWindow) -> Void
        private var attached: @MainActor (NativeWindowCloseAttachment) -> Void

        init(ownerID: ObjectIdentifier, onShouldClose: @escaping @MainActor (NativeWindowCloseAttachment) -> Bool,
             onClose: @escaping @MainActor () -> Void,
             onAttach: @escaping @MainActor (NativeWindowCloseAttachment) -> Void,
             onAttachWindow: @escaping @MainActor (NSWindow) -> Void = { _ in }) {
            if Self.lastOrder < UInt64.max { Self.lastOrder += 1; order = Self.lastOrder }
            else { order = nil }
            self.ownerID = ownerID
            shouldClose = onShouldClose; didClose = onClose; attached = onAttach; attachedWindow = onAttachWindow
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        func update(ownerID: ObjectIdentifier, onShouldClose: @escaping @MainActor (NativeWindowCloseAttachment) -> Bool,
                    onClose: @escaping @MainActor () -> Void,
                    onAttach: @escaping @MainActor (NativeWindowCloseAttachment) -> Void,
             onAttachWindow: @escaping @MainActor (NSWindow) -> Void = { _ in }) {
            self.ownerID = ownerID
            shouldClose = onShouldClose; didClose = onClose; attached = onAttach; attachedWindow = onAttachWindow
            attachIfPossible()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfPossible()
        }
        private func attachIfPossible() {
            guard let window, let order else { return }
            NativeWindowCloseProxy.install(in: window, order: order, ownerID: ownerID, onShouldClose: shouldClose,
                                           onClose: didClose, onAttach: attached, onAttachWindow: attachedWindow)
        }
    }
}

/// Forward every optional delegate selector except the two deliberately
/// intercepted lifecycle methods. Never replace SwiftUI's behavior with a
/// partial delegate, subclass a private window, or swizzle AppKit methods.
@MainActor
final class NativeWindowCloseProxy: NSObject, NSWindowDelegate {
    private static var associationKey: UInt8 = 0
    private weak var window: NSWindow?
    private var originalDelegate: (any NSWindowDelegate)?
    private var latestOrder: UInt64
    private var ownerID: ObjectIdentifier
    private var ownerLeaseID = UUID()
    private var onShouldClose: @MainActor (NativeWindowCloseAttachment) -> Bool
    private var onClose: @MainActor () -> Void
    private var hasClosed = false

    private init(window: NSWindow, order: UInt64, ownerID: ObjectIdentifier,
                 onShouldClose: @escaping @MainActor (NativeWindowCloseAttachment) -> Bool,
                 onClose: @escaping @MainActor () -> Void) {
        self.window = window; latestOrder = order
        self.ownerID = ownerID
        originalDelegate = window.delegate
        self.onShouldClose = onShouldClose; self.onClose = onClose
        super.init()
    }

    @discardableResult
    static func install(in window: NSWindow, order: UInt64, ownerID: ObjectIdentifier,
                        onShouldClose: @escaping @MainActor (NativeWindowCloseAttachment) -> Bool,
                        onClose: @escaping @MainActor () -> Void,
                        onAttach: @MainActor (NativeWindowCloseAttachment) -> Void = { _ in },
                        onAttachWindow: @MainActor (NSWindow) -> Void = { _ in }) -> NativeWindowCloseProxy {
        let proxy: NativeWindowCloseProxy
        let publishesAttachment: Bool
        if let existing = objc_getAssociatedObject(window, &associationKey) as? NativeWindowCloseProxy {
            // A replaced external delegate is not silently overwritten. Its
            // getters fail closed, preventing editable admission until resolved.
            guard existing.isInstalled, order >= existing.latestOrder else { return existing }
            proxy = existing
            publishesAttachment = order != existing.latestOrder || ownerID != existing.ownerID
            if ownerID != existing.ownerID {
                proxy.ownerID = ownerID
                proxy.ownerLeaseID = UUID()
            }
            proxy.latestOrder = order
            proxy.onShouldClose = onShouldClose; proxy.onClose = onClose
        } else {
            publishesAttachment = true
            proxy = NativeWindowCloseProxy(window: window, order: order, ownerID: ownerID,
                                          onShouldClose: onShouldClose, onClose: onClose)
            objc_setAssociatedObject(window, &associationKey, proxy, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            window.delegate = proxy
        }
        // Publishing new closure values on every representable update would
        // mutate the observable owner and cause a render/update feedback loop.
        if publishesAttachment {
            let attachment = proxy.attachment()
            onAttachWindow(window)
            // Attaching the native window may synchronously install another
            // owner/host. Never publish the displaced capability afterward.
            if attachment.isCurrent() { onAttach(attachment) }
        }
        return proxy
    }

    var isInstalled: Bool {
        guard !hasClosed, let window else { return false }
        return window.delegate === self
            && objc_getAssociatedObject(window, &Self.associationKey) as? NativeWindowCloseProxy === self
    }

    private func attachment() -> NativeWindowCloseAttachment {
        let order = latestOrder, lease = ownerLeaseID
        let attachedWindow = window
        let current: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.isInstalled && self.latestOrder == order && self.ownerLeaseID == lease
        }
        return NativeWindowCloseAttachment(ownerID: ownerID, ownerLeaseID: lease,
            isCurrent: current,
            compositionIsClear: { [weak self] in current() && self?.compositionIsClear() == true },
            retry: { [weak self, weak attachedWindow] in
                #if FUSION_OFFLINE_QA_PROFILE
                Logger(subsystem: "com.obsidian-raven.fusion.qa", category: "NativeClose").notice("stage=retry-enter")
                #endif
                guard let self, let attachedWindow, self.window === attachedWindow, current() else { return }
                #if FUSION_OFFLINE_QA_PROFILE
                Logger(subsystem: "com.obsidian-raven.fusion.qa", category: "NativeClose").notice("stage=retry-admitted sheet=\(attachedWindow.attachedSheet != nil, privacy: .public)")
                #endif
                attachedWindow.performClose(nil)
            }, currentWindow: { [weak attachedWindow] in current() ? attachedWindow : nil })
    }

    func compositionIsClear() -> Bool {
        guard isInstalled, let window else { return false }
        // Includes the SwiftUI chat TextEditor's native input client. Query the
        // exact owning window before prompts can move focus or commit marked text.
        if let input = window.firstResponder as? any NSTextInputClient, input.hasMarkedText() { return false }
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        #if FUSION_OFFLINE_QA_PROFILE
        Logger(subsystem: "com.obsidian-raven.fusion.qa", category: "NativeClose").notice("stage=proxy-enter sheet=\(sender.attachedSheet != nil, privacy: .public)")
        #endif
        guard sender === window, compositionIsClear() else { return false }
        #if FUSION_OFFLINE_QA_PROFILE
        Logger(subsystem: "com.obsidian-raven.fusion.qa", category: "NativeClose").notice("stage=proxy-composition-clear")
        #endif
        guard originalDelegate?.windowShouldClose?(sender) != false else { return false }
        #if FUSION_OFFLINE_QA_PROFILE
        Logger(subsystem: "com.obsidian-raven.fusion.qa", category: "NativeClose").notice("stage=proxy-original-allowed")
        #endif
        // The original delegate is allowed to change state. Root's final exact
        // revision decision always runs after it and without an intervening await.
        guard compositionIsClear() else { return false }
        let allowed = onShouldClose(attachment())
        #if FUSION_OFFLINE_QA_PROFILE
        Logger(subsystem: "com.obsidian-raven.fusion.qa", category: "NativeClose").notice("stage=proxy-result allowed=\(allowed, privacy: .public)")
        #endif
        return allowed
    }

    func windowWillClose(_ notification: Notification) {
        guard !hasClosed, let closedWindow = notification.object as? NSWindow, closedWindow === window else { return }
        #if FUSION_OFFLINE_QA_PROFILE
        Logger(subsystem: "com.obsidian-raven.fusion.qa", category: "NativeClose").notice("stage=will-close")
        #endif
        hasClosed = true
        let original = originalDelegate
        let callback = onClose
        onClose = {}; onShouldClose = { _ in false }
        // Latch root retirement before forwarding the native lifecycle event.
        // Keep the original delegate alive through its callback and break all
        // retained delegate/callback links only after the real close.
        callback()
        original?.windowWillClose?(notification)
        if closedWindow.delegate === self { closedWindow.delegate = original }
        if objc_getAssociatedObject(closedWindow, &Self.associationKey) as? NativeWindowCloseProxy === self {
            objc_setAssociatedObject(closedWindow, &Self.associationKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        originalDelegate = nil; window = nil
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || originalDelegate?.responds(to: selector) == true
    }
    override func forwardingTarget(for selector: Selector!) -> Any? {
        if originalDelegate?.responds(to: selector) == true { return originalDelegate }
        return super.forwardingTarget(for: selector)
    }
}
