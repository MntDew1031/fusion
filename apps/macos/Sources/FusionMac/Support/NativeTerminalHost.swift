import AppKit
import SwiftUI

/// SwiftUI mounts the window-owned native view. It neither starts/stops a shell
/// nor constructs an output consumer. View replacement only changes attachment.
struct NativeTerminalHost: NSViewRepresentable {
    let binding: NativeTerminalRendererBinding
    let isVisible: Bool
    var focusRequestID: UUID?
    var admitsInput: () -> Bool
    var isFocusRequestCurrent: (UUID) -> Bool
    var onFocus: () -> Void

    func makeNSView(context: Context) -> NativeTerminalMountView {
        let host = NativeTerminalMountView()
        configure(host)
        return host
    }
    func updateNSView(_ host: NativeTerminalMountView, context: Context) { configure(host) }
    static func dismantleNSView(_ host: NativeTerminalMountView, coordinator: ()) { host.unbind() }
    private func configure(_ host: NativeTerminalMountView) {
        _ = host.bind(binding, visible: isVisible, focusRequestID: focusRequestID,
                      admitsInput: admitsInput, isFocusRequestCurrent: isFocusRequestCurrent, onFocus: onFocus)
    }
}

@MainActor
final class NativeTerminalMountView: NSView {
    private static var lastCreationOrder: UInt64 = 0
    let attachmentID = UUID()
    let creationOrder: UInt64? = NativeTerminalMountView.claimCreationOrder()
    private weak var binding: NativeTerminalRendererBinding?
    private var requestedVisibility = false
    private var admitsInput: () -> Bool = { false }
    private var isFocusRequestCurrent: (UUID) -> Bool = { _ in false }
    private var onFocus: () -> Void = {}
    private var pendingFocusRequestID: UUID?
    private var appliedFocusRequestID: UUID?
    private var scheduledFocusRequestID: UUID?
    private var focusScheduleToken: UUID?
    private weak var observedWindow: NSWindow?
    private weak var lastObservedResponder: NSResponder?
    private weak var lastObservedResponderOwner: NSView?

    override var isFlipped: Bool { true }

    deinit { NotificationCenter.default.removeObserver(self) }

    @discardableResult
    func bind(_ binding: NativeTerminalRendererBinding, visible: Bool,
              focusRequestID: UUID? = nil, admitsInput: @escaping () -> Bool,
              isFocusRequestCurrent: @escaping (UUID) -> Bool = { _ in false },
              onFocus: @escaping () -> Void = {}) -> Bool {
        guard let creationOrder else { return false }
        if let previous = self.binding, previous !== binding {
            guard !hasRendererMarkedText(previous) else { return false }
            unbind()
        }
        // Search uses a shared native field editor, outside TerminalView's own
        // marked-text state. Do not hide or transfer that active composition.
        if (!visible || binding.hostView.superview !== self), hasRendererMarkedText(binding) { return false }
        guard binding.claimHost(self, attachmentID: attachmentID, creationOrder: creationOrder) else { return false }
        let changed = self.binding !== binding
        self.binding = binding
        if changed { appliedFocusRequestID = nil; scheduledFocusRequestID = nil; focusScheduleToken = nil }
        self.admitsInput = admitsInput; self.isFocusRequestCurrent = isFocusRequestCurrent; self.onFocus = onFocus
        pendingFocusRequestID = focusRequestID
        binding.renderer.setInteractionCallbacks(admitUserInput: { [weak self, weak binding] in
            guard let self, let binding else { return false }
            return self.binding === binding && binding.ownsHost(attachmentID: self.attachmentID) &&
                self.window != nil && !self.isHiddenOrHasHiddenAncestor && self.admitsInput()
        }, didFocus: { [weak self, weak binding] in
            guard let self, let binding, self.binding === binding,
                  binding.ownsHost(attachmentID: self.attachmentID),
                  !self.isHiddenOrHasHiddenAncestor, self.admitsInput() else { return }
            self.onFocus()
        })
        binding.renderer.setAccessibilityAdmission { [weak self, weak binding] in
            guard let self, let binding, self.binding === binding,
                  binding.ownsHost(attachmentID: self.attachmentID),
                  self.requestedVisibility, let window = self.window,
                  binding.hostView.superview === self, binding.hostView.window === window,
                  !self.isHiddenOrHasHiddenAncestor,
                  !binding.hostView.isHiddenOrHasHiddenAncestor else { return false }
            return true
        }
        if binding.hostView.superview !== self {
            binding.hostView.removeFromSuperview()
            addSubview(binding.hostView)
        }
        guard binding.setVisible(visible) else { return false }
        requestedVisibility = visible
        if !visible { resignOwnedFocus() }
        needsLayout = true
        applyFocusIfAttached()
        return true
    }

    func unbind() {
        guard let binding, !hasRendererMarkedText(binding) else { return }
        // A stale dismantle cannot clear callbacks or detach the current view.
        guard binding.releaseHost(attachmentID: attachmentID) else { return }
        binding.renderer.setInteractionCallbacks(admitUserInput: { false }, didFocus: {})
        binding.renderer.setAccessibilityAdmission { false }
        resignOwnedFocus()
        if binding.hostView.superview === self { binding.hostView.removeFromSuperview() }
        self.binding = nil
        pendingFocusRequestID = nil; scheduledFocusRequestID = nil; focusScheduleToken = nil
        appliedFocusRequestID = nil; admitsInput = { false }; isFocusRequestCurrent = { _ in false }; onFocus = {}
    }

    override func layout() {
        super.layout()
        guard let binding, binding.ownsHost(attachmentID: attachmentID), requestedVisibility,
              !isHiddenOrHasHiddenAncestor else { return }
        binding.layout(width: Double(bounds.width), height: Double(bounds.height))
        applyFocusIfAttached()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeAttachedWindow()
        applyFocusIfAttached()
    }
    func resumePendingFocusAfterReveal() { applyFocusIfAttached() }

    private func applyFocusIfAttached() {
        guard let binding, binding.ownsHost(attachmentID: attachmentID), requestedVisibility,
              let request = pendingFocusRequestID, appliedFocusRequestID != request,
              scheduledFocusRequestID != request, let expectedWindow = window,
              !isHiddenOrHasHiddenAncestor, admitsInput() else { return }
        let token = UUID(); focusScheduleToken = token; scheduledFocusRequestID = request
        DispatchQueue.main.async { [weak self, weak binding, weak expectedWindow] in
            guard let self, self.focusScheduleToken == token, self.scheduledFocusRequestID == request else { return }
            self.focusScheduleToken = nil; self.scheduledFocusRequestID = nil
            guard let binding, let expectedWindow, self.binding === binding,
                  binding.ownsHost(attachmentID: self.attachmentID), self.window === expectedWindow,
                  self.pendingFocusRequestID == request, self.isFocusRequestCurrent(request),
                  self.requestedVisibility, !self.isHiddenOrHasHiddenAncestor, self.admitsInput() else { return }
            if expectedWindow.makeFirstResponder(binding.hostView),
               expectedWindow.firstResponder === binding.hostView,
               binding.ownsHost(attachmentID: self.attachmentID), self.isFocusRequestCurrent(request) {
                self.appliedFocusRequestID = request
            }
        }
    }

    private func observeAttachedWindow() {
        guard observedWindow !== window else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didUpdateNotification, object: observedWindow)
        observedWindow = window
        lastObservedResponder = nil; lastObservedResponderOwner = nil
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidUpdate(_:)),
                name: NSWindow.didUpdateNotification, object: window)
        }
    }

    @objc private func windowDidUpdate(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window,
              observedWindow === window, let binding, binding.ownsHost(attachmentID: attachmentID),
              binding.hostView.superview === self, binding.hostView.window === window else { return }
        let responder = window.firstResponder
        let owner = responder.flatMap { ownedResponderView($0, binding: binding, window: window) }
        let changed = lastObservedResponder !== responder || lastObservedResponderOwner !== owner
        // Also observe transitions away. A shared field editor may be reused
        // for another control without changing its own object identity.
        lastObservedResponder = responder; lastObservedResponderOwner = owner
        guard changed, let owner, owner !== binding.hostView,
              requestedVisibility, !isHiddenOrHasHiddenAncestor, !owner.isHiddenOrHasHiddenAncestor,
              binding.renderer.isVisible, admitsInput() else { return }
        // Native child fields bypass TerminalView.becomeFirstResponder. Record
        // accepted focus only; do not issue another responder request or input.
        onFocus()
    }

    private func ownedResponderView(_ responder: NSResponder, binding: NativeTerminalRendererBinding,
                                    window: NSWindow) -> NSView? {
        guard binding.hostView.superview === self else { return nil }
        return rendererResponderView(responder, binding: binding, window: window)
    }

    private func hasRendererMarkedText(_ binding: NativeTerminalRendererBinding) -> Bool {
        if binding.hasMarkedText { return true }
        guard let window = binding.hostView.window, let responder = window.firstResponder,
              let input = responder as? any NSTextInputClient, input.hasMarkedText() else { return false }
        return rendererResponderView(responder, binding: binding, window: window) != nil
    }

    private func rendererResponderView(_ responder: NSResponder, binding: NativeTerminalRendererBinding,
                                       window: NSWindow) -> NSView? {
        guard binding.hostView.window === window else { return nil }
        if let editor = responder as? NSTextView, editor.isFieldEditor {
            // Window field editors are shared. Neither their delegate nor their
            // parent alone proves which current control owns editing.
            func owner(in view: NSView) -> NSControl? {
                if let control = view as? NSControl, control.window === window,
                   control.currentEditor() === editor { return control }
                for child in view.subviews {
                    if let found = owner(in: child) { return found }
                }
                return nil
            }
            return owner(in: binding.hostView)
        }
        guard let view = responder as? NSView, view.window === window,
              view === binding.hostView || view.isDescendant(of: binding.hostView) else { return nil }
        return view
    }

    private func resignOwnedFocus() {
        guard let binding, !binding.hasMarkedText, let window, let responder = window.firstResponder,
              ownedResponderView(responder, binding: binding, window: window) != nil else { return }
        if let input = responder as? any NSTextInputClient, input.hasMarkedText() { return }
        window.makeFirstResponder(nil)
    }
    private static func claimCreationOrder() -> UInt64? {
        guard lastCreationOrder < UInt64.max else { return nil }
        lastCreationOrder += 1
        return lastCreationOrder
    }
}
