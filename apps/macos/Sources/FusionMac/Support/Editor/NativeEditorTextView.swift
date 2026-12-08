import AppKit
import SwiftUI

/// Kept private to the retained session/host boundary, not a second model.
@MainActor
final class NativeEditorTextView: NSTextView {
    weak var session: NativeEditorSession?
    var didAcquireFocus: (() -> Void)?
    private struct ActiveCompletion {
        let invocation: NativeEditorSession.CompletionInvocation
        var expectedRevision: UInt64
        var expectedSelection: NSRange
    }
    private var activeCompletion: ActiveCompletion?
    private var isApplyingCompletion = false
    var isApplyingCompletionMutation: Bool { isApplyingCompletion }
    override var undoManager: UndoManager? { session?.nativeUndoManager }

    // Own the actions here so native menus cannot fall through to the window's history.
    @objc func undo(_ sender: Any?) { session?.nativeUndoManager?.undo() }
    @objc func redo(_ sender: Any?) { session?.nativeUndoManager?.redo() }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(undo(_:)) {
            menuItem.title = undoManager?.undoMenuItemTitle ?? "Undo"
            return undoManager?.canUndo == true
        }
        if menuItem.action == #selector(redo(_:)) {
            menuItem.title = undoManager?.redoMenuItemTitle ?? "Redo"
            return undoManager?.canRedo == true
        }
        return super.validateMenuItem(menuItem)
    }

    override func becomeFirstResponder() -> Bool {
        guard !isHiddenOrHasHiddenAncestor else { return false }
        let accepted = super.becomeFirstResponder()
        if accepted { didAcquireFocus?() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        // Some responder transitions reach this before resolving completion.
        // Discard eagerly as a second boundary beside the movement whitelist.
        invalidateActiveCompletion()
        // Semantic results may be pending without an AppKit lexical popup.
        // Losing focus invalidates their captured editor generation as well.
        let owner = session
        owner?.completionDidInvalidate()
        let accepted = super.resignFirstResponder()
        if accepted { owner?.nativeTextDidResignFocus() }
        return accepted
    }

    func configurePlainText() {
        isRichText = false
        importsGraphics = false
        isEditable = true
        isSelectable = true
        isVerticallyResizable = true
        isHorizontallyResizable = false
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        autoresizingMask = [.width]
        textContainerInset = NSSize(width: 12, height: 12)
        font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textColor = NSColor(Spectrum.text)
        backgroundColor = NSColor(Spectrum.field)
        insertionPointColor = NSColor(Spectrum.accent)
        drawsBackground = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        smartInsertDeleteEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        if #available(macOS 15.0, *) { writingToolsBehavior = .none }
        usesRuler = false
        setAccessibilityLabel("Text editor")
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        guard let session, session.permitsEditing else { return }
        guard session.beginNativeTextOperation() else { return }
        defer { session.endNativeTextOperation() }
        if !isApplyingCompletion { invalidateActiveCompletion() }
        let finishesComposition = hasMarkedText()
        if finishesComposition {
            guard session.validateCompositionCommit(insertString, replacementRange: replacementRange) else { return }
            session.beginCompositionMutation()
        }
        defer {
            if finishesComposition { session.endCompositionMutation() }
            else { session.compositionDidChange() }
        }
        guard session.permitsEditing else { return }
        super.insertText(insertString, replacementRange: replacementRange)
    }

    /// Insert indentation as a normal native edit so validation, undo, and
    /// composition stay on the same path as typed text. Plain Tab keeps the
    /// document's literal tab convention; no silent whitespace conversion.
    override func insertTab(_ sender: Any?) {
        guard let session, session.permitsEditing, !hasMarkedText(), !session.isComposing else { return }
        // An accepted completion's remaining arguments own Tab first. AppKit's
        // completion panel consumes its own keys and never reaches this method,
        // so the popup keeps priority; with no navigation Tab stays ordinary.
        if !isApplyingCompletion, session.hasActiveSnippetPlaceholders,
           session.advanceSnippetPlaceholder(reverse: false) { return }
        insertText("\t", replacementRange: selectedRange())
    }

    /// Shift-Tab steps back through those arguments and is otherwise unchanged.
    override func insertBacktab(_ sender: Any?) {
        guard let session, session.permitsEditing, !hasMarkedText(), !session.isComposing else {
            super.insertBacktab(sender)
            return
        }
        if !isApplyingCompletion, session.hasActiveSnippetPlaceholders,
           session.advanceSnippetPlaceholder(reverse: true) { return }
        super.insertBacktab(sender)
    }

    /// Escape ends placeholder navigation without mutating text, selection or
    /// undo. Without navigation the ordinary cancel behavior is preserved.
    override func cancelOperation(_ sender: Any?) {
        if let session, session.exitSnippetPlaceholders() { return }
        super.cancelOperation(sender)
    }

    /// Keep AppKit's completion panel, keyboard navigation and final insertion.
    /// The retained session supplies only bounded lexical candidates.
    override var rangeForUserCompletion: NSRange {
        ensureActiveCompletion()?.invocation.result.range ?? NSRange(location: NSNotFound, length: 0)
    }

    override func complete(_ sender: Any?) {
        invalidateActiveCompletion()
        if session?.requestSemanticCompletion() == true { return }
        guard ensureActiveCompletion() != nil else { return }
        super.complete(sender)
    }

    override func insertCompletion(_ word: String, forPartialWordRange charRange: NSRange,
                                   movement: Int, isFinal flag: Bool) {
        // Only explicit Return or Tab commits a highlighted row. AppKit reports
        // clicks and focus-driven finalization as `other`; those dismiss safely.
        let finalMovementIsExplicit = !flag || movement == NSTextMovement.cancel.rawValue ||
            movement == NSTextMovement.return.rawValue || movement == NSTextMovement.tab.rawValue
        let wordBelongsToInvocation = movement == NSTextMovement.cancel.rawValue
            ? word == activeCompletion?.invocation.prefix
            : activeCompletion?.invocation.result.candidates.contains(word) == true
        guard let session, let active = activeCompletion,
              active.invocation.result.range == charRange,
              active.expectedSelection == selectedRange(),
              session.permitsCompletion(active.invocation, expectedRevision: active.expectedRevision),
              finalMovementIsExplicit,
              wordBelongsToInvocation,
              session.completionWillInsert(active.invocation, expectedRevision: active.expectedRevision) else {
            invalidateActiveCompletion()
            return
        }
        // AppKit normally inserts every highlighted row as a tentative edit.
        // Keep popup navigation read-only so lifecycle invalidation never has a
        // preview mutation to roll back and the document revision stays stable.
        guard flag else { return }
        activeCompletion = nil
        guard movement != NSTextMovement.cancel.rawValue else {
            session.completionDidInsert(isFinal: true)
            return
        }
        guard session.beginNativeTextOperation() else { return }
        isApplyingCompletion = true
        defer { isApplyingCompletion = false; session.endNativeTextOperation() }
        super.insertCompletion(word, forPartialWordRange: charRange, movement: movement, isFinal: true)
        session.completionDidInsert(isFinal: true)
    }

    func activeCompletionCandidates(for range: NSRange) -> [String]? {
        guard let active = ensureActiveCompletion(), active.invocation.result.range == range,
              active.expectedSelection == selectedRange() else { return nil }
        return active.invocation.result.candidates
    }

    private func ensureActiveCompletion() -> ActiveCompletion? {
        if let activeCompletion {
            guard let session,
                  session.permitsCompletion(activeCompletion.invocation,
                    expectedRevision: activeCompletion.expectedRevision) else {
                invalidateActiveCompletion()
                return nil
            }
            return activeCompletion
        }
        guard let session, let invocation = session.makeCompletionInvocation(),
              session.completionDidBegin(invocation) else { return nil }
        let active = ActiveCompletion(invocation: invocation, expectedRevision: session.document.revision,
                                      expectedSelection: selectedRange())
        activeCompletion = active
        return active
    }

    private func invalidateActiveCompletion() {
        guard activeCompletion != nil else { return }
        activeCompletion = nil
        session?.completionDidInvalidate()
    }

    /// Session-owned invalidation must also discard AppKit callback state. It
    /// intentionally does not call back into the session a second time.
    func discardActiveCompletion() {
        activeCompletion = nil
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard let session, session.permitsEditing else { return }
        invalidateActiveCompletion()
        session.beginCompositionMutation()
        defer { session.endCompositionMutation() }
        guard session.permitsEditing else { return }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override func unmarkText() {
        guard let session, session.permitsEditing else { return }
        guard session.beginNativeTextOperation() else { return }
        defer { session.endNativeTextOperation() }
        super.unmarkText()
        session.compositionDidChange()
    }

    override func doCommand(by selector: Selector) {
        guard let session else { super.doCommand(by: selector); return }
        if selector == #selector(undo(_:)) { undo(nil); return }
        if selector == #selector(redo(_:)) { redo(nil); return }
        let entered = session.beginNativeTextOperation()
        defer { if entered { session.endNativeTextOperation() } }
        super.doCommand(by: selector)
    }

    override func paste(_ sender: Any?) {
        guard let session, session.permitsEditing else { return }
        guard session.beginNativeTextOperation() else { return }
        defer { session.endNativeTextOperation() }
        super.paste(sender)
    }

    override func cut(_ sender: Any?) {
        guard let session, session.permitsEditing else { return }
        guard session.beginNativeTextOperation() else { return }
        defer { session.endNativeTextOperation() }
        super.cut(sender)
    }

    override func deleteBackward(_ sender: Any?) {
        guard let session, session.permitsEditing else { return }
        guard session.beginNativeTextOperation() else { return }
        defer { session.endNativeTextOperation() }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        guard let session, session.permitsEditing else { return }
        guard session.beginNativeTextOperation() else { return }
        defer { session.endNativeTextOperation() }
        super.deleteForward(sender)
    }

    override func performFindPanelAction(_ sender: Any?) {
        guard let session else { super.performFindPanelAction(sender); return }
        let entered = session.beginNativeTextOperation()
        defer { if entered { session.endNativeTextOperation() } }
        super.performFindPanelAction(sender)
    }

    override func performTextFinderAction(_ sender: Any?) {
        guard let session else { super.performTextFinderAction(sender); return }
        let entered = session.beginNativeTextOperation()
        defer { if entered { session.endNativeTextOperation() } }
        super.performTextFinderAction(sender)
    }

    /// Terminal cleanup only, after the session has detached its delegate and
    /// denied mutation. Reversible close/quit holds must never call this path.
    func discardMarkedTextForDisposal() {
        guard session == nil, delegate == nil, !isEditable, !allowsUndo, hasMarkedText() else { return }
        super.unmarkText()
        // NSTextInputContext requires its client to clear the marked range
        // when notifying the system that this conversion session is discarded.
        inputContext?.discardMarkedText()
    }
}
