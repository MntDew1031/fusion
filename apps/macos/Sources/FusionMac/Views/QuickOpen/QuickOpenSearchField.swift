import AppKit
import SwiftUI

/// The palette and retained panes live in separate hosting roots. Claim the
/// actual window responder once the search field is attached, rather than
/// relying on a FocusState request in a different hosting root.
struct QuickOpenSearchField: NSViewRepresentable {
    @Binding var query: String
    let isActive: () -> Bool
    let canCancel: () -> Bool
    let onOpen: () -> Void
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> QuickOpenNativeSearchField {
        QuickOpenNativeSearchField()
    }

    func updateNSView(_ field: QuickOpenNativeSearchField, context: Context) {
        field.configure(query: query, isActive: isActive, canCancel: canCancel,
            onChange: { query = $0 }, onOpen: onOpen,
            onNext: onNext, onPrevious: onPrevious, onCancel: onCancel)
    }

    static func dismantleNSView(_ field: QuickOpenNativeSearchField, coordinator: ()) {
        field.invalidate()
    }
}

@MainActor
final class QuickOpenNativeSearchField: NSTextField, NSTextFieldDelegate {
    private var active: () -> Bool = { false }
    private var cancellable: () -> Bool = { false }
    private var changed: (String) -> Void = { _ in }
    private var open: () -> Void = {}
    private var next: () -> Void = {}
    private var previous: () -> Void = {}
    private var cancel: () -> Void = {}
    private var claimingFocus = false
    private var claimedFocus = false
    private var focusScheduled = false
    private var invalidated = false

    init() {
        super.init(frame: .zero)
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        font = .systemFont(ofSize: 14)
        textColor = .labelColor
        placeholderString = "Search project files by name or path…"
        setAccessibilityLabel("Quick Open file search")
        delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(query: String, isActive: @escaping () -> Bool, canCancel: @escaping () -> Bool,
                   onChange: @escaping (String) -> Void, onOpen: @escaping () -> Void,
                   onNext: @escaping () -> Void, onPrevious: @escaping () -> Void,
                   onCancel: @escaping () -> Void) {
        active = isActive; cancellable = canCancel; changed = onChange; open = onOpen
        next = onNext; previous = onPrevious; cancel = onCancel
        // Observation refreshes must not overwrite the input method's marked text.
        if (currentEditor() as? NSTextView)?.hasMarkedText() != true, stringValue != query {
            stringValue = query
        }
        scheduleFocus()
    }

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); scheduleFocus() }
    override func layout() { super.layout(); scheduleFocus() }

    private func claimFocus(in expectedWindow: NSWindow) -> Bool {
        guard !invalidated, !claimedFocus, !claimingFocus, active(),
              let window, window === expectedWindow, !isHiddenOrHasHiddenAncestor,
              bounds.width > 0 else { return false }
        let transient = window.firstResponder as? QuickOpenTransientInputView
        if (window.firstResponder as? any NSTextInputClient)?.hasMarkedText() == true {
            transient?.waitForComposition(field: self)
            return false
        }
        let selection = transient?.selectionForHandoff()
        if let text = transient?.textForHandoff() { stringValue = text }
        claimingFocus = true
        defer { claimingFocus = false }
        claimedFocus = window.makeFirstResponder(self)
        if claimedFocus, let selection, let editor = currentEditor() as? NSTextView {
            editor.setSelectedRange(selection)
        }
        return claimedFocus
    }

    private func scheduleFocus() {
        guard !invalidated, !claimedFocus, let expectedWindow = window else { return }
        // Once attached and laid out, claim immediately: an extra dispatch hop
        // leaves the old editor accepting keystrokes under a visible palette.
        if claimFocus(in: expectedWindow) { return }
        guard !focusScheduled else { return }
        focusScheduled = true
        DispatchQueue.main.async { [weak self, weak expectedWindow] in
            guard let self else { return }
            self.focusScheduled = false
            guard let expectedWindow else { return }
            _ = self.claimFocus(in: expectedWindow)
        }
    }

    func resumeCompositionHandoff() { scheduleFocus() }

    func invalidate() {
        invalidated = true
        active = { false }; cancellable = { false }; changed = { _ in }
        open = {}; next = {}; previous = {}; cancel = {}
        delegate = nil
    }

    func controlTextDidChange(_ notification: Notification) {
        guard !invalidated, active() else { return }
        changed(stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === self, currentEditor() === textView, window?.firstResponder === textView,
              !invalidated, !textView.hasMarkedText() else { return false }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            guard cancellable() else { return false }
            cancel()
            return true
        }
        guard active() else { return false }
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)): open()
        case #selector(NSResponder.moveDown(_:)): next()
        case #selector(NSResponder.moveUp(_:)): previous()
        default: return false
        }
        return true
    }
}


/// Receives input in this window during the synchronous command-to-palette gap.
/// AppKit owns selection and composition; no keyboard monitor or custom text client.
@MainActor
final class QuickOpenTransientInputView: NSTextView, NSTextViewDelegate {
    private weak var workspace: WorkspaceStore?
    private weak var expectedWindow: NSWindow?
    private weak var pendingField: QuickOpenNativeSearchField?
    private var presentationID: UUID?
    private var paneID: UUID?
    private var pendingHandoffID: UUID?
    private var discardingComposition = false

    init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        isRichText = false
        importsGraphics = false
        drawsBackground = false
        delegate = self
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func bind(workspace: WorkspaceStore, window: NSWindow, presentationID: UUID, targetPaneID: UUID) {
        self.workspace = workspace; expectedWindow = window
        self.presentationID = presentationID; paneID = targetPaneID
        pendingField = nil; pendingHandoffID = nil
        string = workspace.quickOpen.query
        setSelectedRange(NSRange(location: string.utf16.count, length: 0))
    }
    func unbind() {
        workspace = nil; expectedWindow = nil; pendingField = nil; pendingHandoffID = nil
        presentationID = nil; paneID = nil
        string = ""
    }
    private var ownsPresentation: Bool {
        guard let workspace, !workspace.isClosed, !workspace.isInputFrozen,
              let expectedWindow, window === expectedWindow, let presentationID,
              workspace.quickOpen.presentationID == presentationID,
              workspace.quickOpen.targetPaneID == paneID else { return false }
        return workspace.quickOpen.isPresented
    }
    private var isCurrent: Bool {
        ownsPresentation && workspace.map { $0.quickOpen.isCurrent(workspace: $0) } == true
    }
    private var ownsInput: Bool { isCurrent && window?.firstResponder === self }
    private var canUpdateTransientText: Bool {
        ownsInput || (discardingComposition && ownsPresentation && window?.firstResponder === self)
    }
    override var acceptsFirstResponder: Bool { isCurrent }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, ownsPresentation, window?.firstResponder === self {
            if hasMarkedText(), !isCurrent {
                // End only this stale search's composition; never publish its text.
                discardingComposition = true
                defer { discardingComposition = false }
                inputContext?.discardMarkedText()
                super.unmarkText()
            } else if hasMarkedText() { super.keyDown(with: event) }
            else { _ = cancelPresentation() }
            return
        }
        guard ownsInput else { return }
        super.keyDown(with: event)
    }
    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        guard canUpdateTransientText else { return }
        super.insertText(insertString, replacementRange: replacementRange)
        publishCommittedText()
    }
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard canUpdateTransientText else { return }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }
    override func unmarkText() {
        super.unmarkText()
        publishCommittedText()
    }
    override func didChangeText() {
        super.didChangeText()
        publishCommittedText()
    }
    func textForHandoff() -> String? { ownsInput && !hasMarkedText() ? string : nil }
    func selectionForHandoff() -> NSRange? { ownsInput && !hasMarkedText() ? selectedRange() : nil }
    func waitForComposition(field: QuickOpenNativeSearchField) {
        guard ownsInput else { return }
        pendingField = field
    }
    private func publishCommittedText() {
        guard ownsInput, !hasMarkedText(), let workspace else { return }
        workspace.quickOpen.query = string
        guard pendingField != nil, pendingHandoffID == nil else { return }
        let handoffID = UUID()
        pendingHandoffID = handoffID
        let captured = presentationID
        DispatchQueue.main.async { [weak self] in
            guard let self, self.presentationID == captured, self.pendingHandoffID == handoffID else { return }
            self.pendingHandoffID = nil
            guard self.ownsInput, !self.hasMarkedText(),
                  let field = self.pendingField else { return }
            self.pendingField = nil
            field.resumeCompositionHandoff()
        }
    }
    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        // Once mounted, candidate UI follows the visible palette rather than the
        // temporary receiver. No assumptions about window size or screen origin.
        if let field = pendingField, let window, field.window === window {
            actualRange?.pointee = range
            return window.convertToScreen(field.convert(field.bounds, to: nil))
        }
        return super.firstRect(forCharacterRange: range, actualRange: actualRange)
    }
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if textView === self, commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            return cancelPresentation()
        }
        guard textView === self, ownsInput, !hasMarkedText(), let workspace else { return false }
        let store = workspace.quickOpen
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            guard let item = store.selectedItem,
                  store.filteredItems.contains(where: { $0.entry == item.entry }),
                  let target = store.targetPaneID else { return true }
            guard workspace.openProjectFile(item.entry, paneID: target, discovery: store.discovery, isOriginCurrent: store.captureOriginValidator(),
                                          reuseExistingSource: store.fileReference != nil, sourceLine: store.sourceLine) else { return true }
            store.dismiss(); workspace.focus(target)
        case #selector(NSResponder.moveDown(_:)): store.selectNext()
        case #selector(NSResponder.moveUp(_:)): store.selectPrevious()
        default: return false
        }
        return true
    }
    private func cancelPresentation() -> Bool {
        guard ownsPresentation, window?.firstResponder === self, !hasMarkedText(), let workspace else { return false }
        workspace.quickOpen.dismiss()
        if !workspace.hasPendingConfirmation { workspace.focus(workspace.layout.focusedPaneID) }
        return true
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard ownsInput else { return false }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "p" { return true }
        return super.performKeyEquivalent(with: event)
    }
}
