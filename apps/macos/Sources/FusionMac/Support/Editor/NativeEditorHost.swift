import AppKit
import SwiftUI

/// Disposable SwiftUI bridge. The caller retains the session in its pane/buffer
/// store; replacing this view must not replace text, selection or undo history.
struct NativeEditorHost: NSViewRepresentable {
    @Environment(\.workspacePaneRole) private var paneRole: WorkspacePaneRole
    let session: NativeEditorSession
    var fileName: String? = nil
    var focusRequestID: UUID?
    var isFocusRequestCurrent: (UUID) -> Bool = { _ in true }
    var onFocus: () -> Void = {}

    func makeNSView(context: Context) -> NativeEditorMountView {
        let host = NativeEditorMountView()
        // NSRulerView draws beyond its frame unless the native bridge clips descendants.
        host.clipsToBounds = true
        host.bind(session, focusRequestID: focusRequestID, isFocusRequestCurrent: isFocusRequestCurrent, onFocus: onFocus)
        session.updateBackground(NSColor(paneRole.background), attachmentID: host.attachmentID)
        if let fileName { session.configureLanguage(fileName: fileName) }
        return host
    }

    func updateNSView(_ host: NativeEditorMountView, context: Context) {
        host.bind(session, focusRequestID: focusRequestID, isFocusRequestCurrent: isFocusRequestCurrent, onFocus: onFocus)
        session.updateBackground(NSColor(paneRole.background), attachmentID: host.attachmentID)
        if let fileName { session.configureLanguage(fileName: fileName) }
    }

    static func dismantleNSView(_ host: NativeEditorMountView, coordinator: ()) {
        host.unbind()
    }
}

@MainActor
final class NativeEditorMountView: NSView {
    // Order only, with no text/window/session registry. An older disposable view
    // cannot become the latest owner again through a delayed bind callback. Each
    // session stores one high-water mark, not an ever-growing retired-token set.
    private static var lastCreationOrder: UInt64 = 0
    let creationOrder: UInt64? = NativeEditorMountView.claimCreationOrder()
    let attachmentID = UUID()
    private weak var session: NativeEditorSession?
    private var pendingFocusRequestID: UUID?
    private var scheduledFocusRequestID: UUID?
    private var appliedFocusRequestID: UUID?
    private var schedulingToken: UUID?
    private var isFocusRequestCurrent: (UUID) -> Bool = { _ in true }
    private var onFocus: () -> Void = {}

    func bind(_ session: NativeEditorSession, focusRequestID: UUID? = nil,
              isFocusRequestCurrent: @escaping (UUID) -> Bool = { _ in true }, onFocus: @escaping () -> Void = {}) {
        self.onFocus = onFocus
        self.isFocusRequestCurrent = isFocusRequestCurrent
        if self.session !== session {
            self.session?.unmount(attachmentID: attachmentID)
            self.session = session
            appliedFocusRequestID = nil
            scheduledFocusRequestID = nil
            schedulingToken = nil
            session.mount(in: self, attachmentID: attachmentID)
        }
        pendingFocusRequestID = focusRequestID
        applyFocusIfAttached()
    }

    func unbind() {
        session?.unmount(attachmentID: attachmentID)
        session = nil
        pendingFocusRequestID = nil
        scheduledFocusRequestID = nil
        schedulingToken = nil
        appliedFocusRequestID = nil
        isFocusRequestCurrent = { _ in false }
        onFocus = {}
    }

    func didAcquireNativeFocus() {
        guard !isHiddenOrHasHiddenAncestor else { return }
        onFocus()
    }

    override func layout() {
        super.layout()
        session?.resize(attachmentID: attachmentID, to: bounds.size)
        applyFocusIfAttached()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        session?.resumePendingSourceLineScroll(attachmentID: attachmentID)
        applyFocusIfAttached()
    }

    /// Revealing an unchanged retained host does not guarantee a descendant
    /// layout pass. Resume only its existing request through the normal guards.
    func resumePendingFocusAfterReveal() {
        session?.resumePendingSourceLineScroll(attachmentID: attachmentID)
        applyFocusIfAttached()
    }

    private func applyFocusIfAttached() {
        guard let requestID = pendingFocusRequestID, appliedFocusRequestID != requestID,
              scheduledFocusRequestID != requestID, let expectedWindow = window, !isHiddenOrHasHiddenAncestor else { return }
        scheduledFocusRequestID = requestID
        let token = UUID()
        schedulingToken = token
        // A hidden outgoing SwiftUI composer clears its FocusState in the
        // current view update. Admit the new editor after that update settles,
        // instead of letting the outgoing fallback undo an immediate focus.
        DispatchQueue.main.async { [weak self, weak expectedSession = session, weak expectedWindow] in
            guard let self, self.scheduledFocusRequestID == requestID, self.schedulingToken == token else { return }
            self.scheduledFocusRequestID = nil
            self.schedulingToken = nil
            guard self.pendingFocusRequestID == requestID, let expectedSession,
                  self.session === expectedSession, let expectedWindow, self.window === expectedWindow,
                  self.isFocusRequestCurrent(requestID),
                  !self.isHiddenOrHasHiddenAncestor else { return }
            if expectedSession.focus(attachmentID: self.attachmentID, requestID: requestID) {
                self.appliedFocusRequestID = requestID
            }
        }
    }

    private static func claimCreationOrder() -> UInt64? {
        guard lastCreationOrder < UInt64.max else { return nil }
        lastCreationOrder += 1
        return lastCreationOrder
    }
}
