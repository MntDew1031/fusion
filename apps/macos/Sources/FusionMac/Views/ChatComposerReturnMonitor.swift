import AppKit
import SwiftUI

/// Keeps SwiftUI's text system intact while deciding Return before NSTextView
/// inserts a newline. Marked text always belongs to the input method.
struct ChatComposerReturnMonitor: NSViewRepresentable {
    let isActive: () -> Bool
    var onFocus: () -> Void = {}
    /// True when an open list above the message box used the key.
    var listKey: (NativeSkillSlashList.Key) -> Bool = { _ in false }
    let send: () -> Void

    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.setAccessibilityElement(false)
        view.configure(isActive: isActive, onFocus: onFocus, listKey: listKey, send: send)
        return view
    }

    func updateNSView(_ view: MarkerView, context: Context) {
        view.configure(isActive: isActive, onFocus: onFocus, listKey: listKey, send: send)
        view.scheduleScrollerUpdate()
    }

    static func dismantleNSView(_ view: MarkerView, coordinator: ()) { view.detach() }

    final class MarkerView: NSView {
        private var monitor: Any?
        private var isActive: () -> Bool = { false }
        private var onFocus: () -> Void = {}
        private var listKey: (NativeSkillSlashList.Key) -> Bool = { _ in false }
        private var send: () -> Void = {}
        private var scrollerUpdateScheduled = false

        func configure(isActive: @escaping () -> Bool, onFocus: @escaping () -> Void = {},
                       listKey: @escaping (NativeSkillSlashList.Key) -> Bool = { _ in false }, send: @escaping () -> Void) {
            self.isActive = isActive
            self.listKey = listKey
            self.onFocus = onFocus
            self.send = send
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { detach() }
            else if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseUp]) { [weak self] event in
                    guard let self else { return event }
                    return self.handle(event)
                }
            }
            scheduleScrollerUpdate()
        }

        override func layout() {
            super.layout()
            scheduleScrollerUpdate()
        }

        func scheduleScrollerUpdate() {
            guard !scrollerUpdateScheduled else { return }
            scrollerUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scrollerUpdateScheduled = false
                self.applyScrollerPolicy()
            }
        }

        /// SwiftUI's scrollIndicators modifier does not change TextEditor's
        /// AppKit scroller. Keep it available for long drafts, but hide its
        /// track while the document fits the field.
        func applyScrollerPolicy() {
            guard !isHiddenOrHasHiddenAncestor, let content = window?.contentView else { return }
            let frame = convert(bounds, to: content)
            guard !frame.isEmpty else { return }
            var pending = [content]
            while let view = pending.popLast() {
                pending.append(contentsOf: view.subviews)
                guard let scroll = view as? NSScrollView,
                      !scroll.isHiddenOrHasHiddenAncestor,
                      let editor = scroll.documentView as? NSTextView, editor.isEditable else { continue }
                let scrollFrame = scroll.convert(scroll.bounds, to: content)
                guard frame.contains(NSPoint(x: scrollFrame.midX, y: scrollFrame.midY)) else { continue }
                if !scroll.autohidesScrollers { scroll.autohidesScrollers = true }
                if scroll.focusRingType != .none { scroll.focusRingType = .none }
                if editor.focusRingType != .none { editor.focusRingType = .none }
                return
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

        /// Internal for real AppKit event/first-responder regression tests.
        func handle(_ event: NSEvent) -> NSEvent? {
            guard event.type == .keyDown || event.type == .leftMouseUp,
                  let window, event.window === window, !isHiddenOrHasHiddenAncestor,
                  let editor = window.firstResponder as? NSTextView, editor.isEditable,
                  !editor.hasMarkedText(), let scroll = editor.enclosingScrollView,
                  scroll.window === window, !scroll.isHiddenOrHasHiddenAncestor else { return event }
            // The background marker covers this composer only. Never consume
            // a Return from a sheet, another editor, or another retained pane.
            let composerFrame = convert(bounds, to: nil)
            let editorFrame = scroll.convert(scroll.bounds, to: nil)
            guard !composerFrame.isEmpty, !editorFrame.isEmpty,
                  composerFrame.intersects(editorFrame),
                  composerFrame.contains(NSPoint(x: editorFrame.midX, y: editorFrame.midY)) else { return event }
            // A folder picker can leave SwiftUI's focus value unchanged while
            // workspace focus moves to Code. Real composer input must restore
            // pane focus before send admission. Other controls may leave this
            // editor as first responder, so mouse input also needs a hit check.
            if event.type == .leftMouseUp {
                guard composerFrame.contains(event.locationInWindow),
                      editorFrame.contains(event.locationInWindow) else { return event }
            }
            onFocus()
            guard event.type == .keyDown, isActive() else { return event }
            // Prompts contain literal code and CLI flags. Configure only this
            // composer's responder before AppKit handles its next keystroke.
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticQuoteSubstitutionEnabled = false
            let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
            let key: NativeSkillSlashList.Key? = switch event.keyCode {
            case 126: .up
            case 125: .down
            case 53: .escape
            case 36, 76: .return
            default: nil
            }
            if modifiers.isEmpty, let key, !(key == .return && event.isARepeat), listKey(key) { return nil }
            guard key == .return else { return event }
            guard modifiers == WorkspaceShortcut.composerSend.appKitModifiers ||
                  modifiers == WorkspaceShortcut.send.appKitModifiers else { return event }
            // Consume blocked/empty Returns too: Shift-Return is the explicit
            // newline gesture. Repeats cannot send a second message.
            if !event.isARepeat { send() }
            return nil
        }
    }
}
