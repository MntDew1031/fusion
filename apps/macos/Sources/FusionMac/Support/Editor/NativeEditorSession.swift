import AppKit
import Foundation
import FusionCore
import Observation
import ObjectiveC

enum NativeEditorError: Error, Equatable {
    case closed, readOnly, editingSuspended, compositionInProgress, invalidRange, rejectedEdit
}

/// One buffer's retained text system. The Core document is the sole committed
/// model; marked text is a temporary native composition, never a saved state.
/// This session consumes supplied text only. It has no file access capability.
@MainActor @Observable
final class NativeEditorSession: NSObject, NSTextViewDelegate {
    enum Mode: Equatable { case editable, readOnlySnapshot }
    static let maximumUndoGroups = EditorRecoveryLimits.maximumGroups
    static let maximumLogicalUndoBytes = EditorRecoveryLimits.maximumLogicalHistoryBytes
    static let maximumReplacementRanges = 4_096
    private static let undoBookkeepingBytes = EditorRecoveryLimits.bookkeepingBytes
    private static let undoHistoryResetMessage = "Undo history was cleared to keep this buffer's history within its limit. The new edit was kept."
    private static var payloadReservationAssociationKey: UInt8 = 0

    let mode: Mode
    private(set) var document: EditorDocument
    private(set) var isClosed = false
    private(set) var statusMessage: String?
    private(set) var logicalUndoBytes = 0
    private(set) var recoveryRevision: UInt64 = 1
    @ObservationIgnored private var historyEdits: [EditorRecoveryEdit] = []
    @ObservationIgnored private var historyCursor = 0
    @ObservationIgnored private var recoveryUnavailable = false
    @ObservationIgnored private var nativeOperationDepth = 0
    @ObservationIgnored private var isReplayingHistory = false
    @ObservationIgnored private var clearAfterHistoryReplay = false
    @ObservationIgnored private var verifiedBaselineRefresh: (before: UInt64, after: UInt64)?
    private struct PendingHistory {
        let text: String
        let selection: EditorRecoverySelection
        var didResetHistory = false
    }
    @ObservationIgnored private var pendingHistory: PendingHistory?
    private(set) var canUndo = false
    private(set) var canRedo = false
    private(set) var isComposing = false
    private(set) var isEditingSuspended = false
    /// Observation invalidation only. AppKit remains the source of truth for
    /// key-window and first-responder state at every command read/invocation.
    private(set) var completionFocusRevision = UUID()
    private(set) var cursorLine = 1
    private(set) var cursorColumn = 1
    private(set) var lineCount = 1
    private(set) var languageName = NativeEditorLanguage.plain.rawValue
    var encodingName: String { document.baseline.format == .utf8WithBOM ? "UTF-8 BOM" : "UTF-8" }
    private(set) var lineEndingName = "None"
    @ObservationIgnored private var presentation: NativeEditorPresentation?

    @ObservationIgnored private let editorUndoManager = NativeEditorUndoManager()
    @ObservationIgnored private let fileWriteSourceLiveness: ProjectFileWriteLivenessLeaf?
    // dispose deliberately retains document/text payload. Keep its quota until
    // the session itself deinitializes, including stale host/caller references.
    @ObservationIgnored private let payloadReservation: ProjectResourceBudget.Reservation?
    @ObservationIgnored private let textView: NativeEditorTextView
    @ObservationIgnored private let scrollView: NativeEditorScrollView
    @ObservationIgnored private weak var mountedHost: NativeEditorMountView?
    @ObservationIgnored private var attachmentID: UUID?
    @ObservationIgnored private var latestHostOrder: UInt64 = 0
    @ObservationIgnored private var lastFocusRequestID: UUID?
    private struct PendingSourceLineScroll {
        let id: UUID
        let revision: UInt64
        let range: NSRange
        let isCurrent: () -> Bool
    }
    @ObservationIgnored private var pendingSourceLineScroll: PendingSourceLineScroll?
    @ObservationIgnored private var sourceLineRequestID: UUID?
    @ObservationIgnored private var delegateOwnsUndoGroup = false
    @ObservationIgnored private var lastRejectedError: (any Error)?
    @ObservationIgnored private var compositionMutationDepth = 0
    @ObservationIgnored private var mutationAdmissionPaused = false
    @ObservationIgnored private var isChangingAttachment = false
    @ObservationIgnored private var isChangingEditingSuspension = false
    @ObservationIgnored private var isDisposing = false
    @ObservationIgnored private var isReconcilingBaseline = false
    @ObservationIgnored private var disposeAfterBaselineReconciliation = false
    @ObservationIgnored private var completionGeneration: UInt64 = 0
    /// Placeholder navigation for the last accepted semantic completion. It is
    /// selection-only state: it owns no text, undo entry or service authority.
    @ObservationIgnored private var snippet: NativeEditorSnippetNavigation?
    /// Set only while this session performs its own navigation selection or
    /// reconciles a tracked in-placeholder edit, so ordinary completion
    /// invalidation still ends navigation everywhere else.
    @ObservationIgnored private var snippetSuppressionDepth = 0
    /// One admitted in-placeholder change awaiting its change notification.
    @ObservationIgnored private var pendingSnippetEdit: NativeEditorSnippetNavigation.Edit?
    @ObservationIgnored private weak var languageDocuments: NativeLanguageServiceDocuments?
    @ObservationIgnored private var languageDocumentID: UUID?
    @ObservationIgnored private var semanticRequestID: UUID?
    @ObservationIgnored private var semanticRequest: Task<Void, Never>?
    @ObservationIgnored private var semanticWindowObserver: NSObjectProtocol?
    @ObservationIgnored private weak var completionObservedWindow: NSWindow?
    @ObservationIgnored private var completionWindowObservers: [NSObjectProtocol] = []
    @ObservationIgnored private let semanticPopup = NativeEditorCompletionPopup()

    struct CompletionInvocation {
        let result: NativeEditorCompletion.Result
        let prefix: String
        fileprivate let language: NativeEditorLanguage
        fileprivate let generation: UInt64
        fileprivate let revision: UInt64
    }

    init(document: EditorDocument, mode: Mode = .editable,
         payloadReservation: ProjectResourceBudget.Reservation? = nil,
         fileWriteSourceLiveness: ProjectFileWriteLivenessLeaf? = nil) {
        self.document = document
        self.mode = mode
        self.payloadReservation = payloadReservation
        self.fileWriteSourceLiveness = fileWriteSourceLiveness
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(containerSize: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        container.widthTracksTextView = true
        textView = NativeEditorTextView(frame: .zero, textContainer: container)
        scrollView = NativeEditorScrollView(frame: .zero)
        super.init()

        // Raw native controls/storage can outlive the session through a retained
        // host or responder reference. The same token follows every payload
        // owner; its idempotent release runs only when the last reference dies.
        if let payloadReservation {
            objc_setAssociatedObject(textView, &Self.payloadReservationAssociationKey, payloadReservation, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            objc_setAssociatedObject(storage, &Self.payloadReservationAssociationKey, payloadReservation, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }

        editorUndoManager.session = self
        editorUndoManager.levelsOfUndo = Self.maximumUndoGroups
        // Every native mutation gets one explicit group; there is no dependency
        // on an event-loop tick to close a group before undo or headless tests.
        editorUndoManager.groupsByEvent = false
        editorUndoManager.setHistoryAllowed(mode == .editable)
        textView.configurePlainText()
        textView.string = document.text
        textView.session = self
        textView.delegate = self
        textView.isEditable = mode == .editable
        textView.allowsUndo = false // The session owns the sole typed text history.
        if mode == .readOnlySnapshot { textView.setAccessibilityLabel("Read-only file preview") }
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.documentView = textView
        let presentation = NativeEditorPresentation(textView: textView, scrollView: scrollView)
        self.presentation = presentation
        presentation.didUpdateCursor = { [weak self] line, column, count, ending in
            guard let self, !self.isClosed else { return }
            if self.cursorLine != line { self.cursorLine = line }
            if self.cursorColumn != column { self.cursorColumn = column }
            if self.lineCount != count { self.lineCount = count }
            if self.lineEndingName != ending { self.lineEndingName = ending }
        }
        presentation.updateCursor()
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(historyOperationDidFinish(_:)),
                                                   name: name, object: editorUndoManager)
        }
    }

    func undoHistorySnapshot() throws -> EditorRecoveryHistory {
        finishPendingHistory()
        guard !isClosed, mode == .editable, !isReplayingHistory, !isReconcilingBaseline,
              !isComposing, !textView.hasMarkedText(),
              compositionMutationDepth == 0, nativeOperationDepth == 0, editorUndoManager.groupingLevel == 0,
              pendingHistory == nil, !recoveryUnavailable, !editorUndoManager.hasUntrackedActions,
              document.text.utf8.elementsEqual(textView.string.utf8) else {
            #if FUSION_OFFLINE_QA_PROFILE
            NSLog("Fusion native Undo snapshot refused %@", historyDiagnosticState)
            #endif
            throw EditorRecoveryError.invalid
        }
        return try EditorRecoveryHistory(edits: historyEdits, cursor: historyCursor, logicalCharge: logicalUndoBytes)
            .validated(current: EditorTextCodec.decodeOwnedSubmittedBytes(document.bytesForExportedCopy(), format: document.baseline.format))
    }

    private func captureSelection() throws -> EditorRecoverySelection {
        let ranges = try textView.selectedRanges.map { value -> Range<Int> in
            let range = value.rangeValue
            guard Self.isValid(range, in: textView.string as NSString) else { throw EditorRecoveryError.invalid }
            return range.location..<(range.location + range.length)
        }
        return try .capture(ranges: ranges, affinity: textView.selectionAffinity == .upstream ? .upstream : .downstream,
                            text: textView.string)
    }

    private func restoreSelection(_ selection: EditorRecoverySelection) throws {
        let ranges = try selection.ranges(in: document.text).map { NSValue(range: NSRange(location: $0.lowerBound, length: $0.count)) }
        textView.setSelectedRanges(ranges, affinity: selection.affinity == .upstream ? .upstream : .downstream, stillSelecting: false)
    }

    func permitsVerifiedBaselineRefresh(from revision: UInt64) -> Bool {
        guard !isClosed, !isReconcilingBaseline, !recoveryUnavailable,
              let proof = verifiedBaselineRefresh else { return false }
        return proof.before == revision && proof.after == recoveryRevision
    }

    private func changedRecovery(verifiedBaselineFrom revision: UInt64? = nil) {
        if revision == nil || verifiedBaselineRefresh?.before != revision || recoveryRevision != revision {
            verifiedBaselineRefresh = nil
        }
        guard !isClosed else { return }
        guard recoveryRevision < UInt64.max else { recoveryUnavailable = true; verifiedBaselineRefresh = nil; return }
        recoveryRevision += 1
    }

    /// Native operation wrappers keep final completion/IME selections in the
    /// same logical group; they do not own another document or Undo stack.
    func beginNativeTextOperation() -> Bool {
        guard permitsEditing, !isReplayingHistory else { return false }
        if nativeOperationDepth == 0 { finishPendingHistory() }
        guard permitsEditing, !isReplayingHistory else { return false }
        nativeOperationDepth += 1
        beginPendingHistory()
        return true
    }

    func endNativeTextOperation() {
        guard nativeOperationDepth > 0 else { return }
        nativeOperationDepth -= 1
        finishPendingHistory()
        updateUndoAvailability()
    }

    private func beginPendingHistory() {
        guard pendingHistory == nil, !isReplayingHistory, !isClosed else { return }
        do { pendingHistory = PendingHistory(text: document.text, selection: try captureSelection()) }
        catch { recoveryUnavailable = true }
    }

    fileprivate func finishPendingHistory() {
        guard nativeOperationDepth == 0, compositionMutationDepth == 0, !isComposing,
              !textView.hasMarkedText(), editorUndoManager.groupingLevel == 0,
              !isReplayingHistory, !isClosed, let pending = pendingHistory else { return }
        pendingHistory = nil
        guard !pending.text.utf8.elementsEqual(document.text.utf8) else {
            if pending.didResetHistory, !recoveryUnavailable { statusMessage = Self.undoHistoryResetMessage }
            return
        }
        do {
            let edit = try EditorRecoveryEdit.capture(action: .edit, before: pending.text, after: document.text,
                beforeSelection: pending.selection, afterSelection: captureSelection())
            try appendHistory(edit)
            if pending.didResetHistory, !recoveryUnavailable { statusMessage = Self.undoHistoryResetMessage }
        } catch {
            recoveryUnavailable = true
            statusMessage = "This editor change could not be recorded for Undo. Save your changes before closing."
        }
    }

    private func appendHistory(_ edit: EditorRecoveryEdit) throws {
        var next = Array(historyEdits.prefix(historyCursor)); next.append(edit)
        if next.count > Self.maximumUndoGroups { next.removeFirst(next.count - Self.maximumUndoGroups) }
        _ = try EditorRecoveryHistory(edits: next, cursor: next.count, logicalCharge: logicalUndoBytes)
        historyEdits = next; historyCursor = next.count
        changedRecovery()
    }

    fileprivate var historyCanUndo: Bool { !recoveryUnavailable && historyCursor > 0 }
    fileprivate var historyCanRedo: Bool { !recoveryUnavailable && historyCursor < historyEdits.count }
    fileprivate func historyActionName(forward: Bool) -> String {
        guard forward ? historyCanRedo : historyCanUndo else { return "" }
        return historyEdits[forward ? historyCursor : historyCursor - 1].action == .agentEdit ? "Agent Edit" : "Edit"
    }
    fileprivate func clearTypedHistory() {
        if isReplayingHistory { clearAfterHistoryReplay = true; return }
        guard !historyEdits.isEmpty || historyCursor != 0 else { return }
        historyEdits.removeAll(); historyCursor = 0
        changedRecovery()
        updateUndoAvailability()
    }
    fileprivate func replayHistory(forward: Bool) -> Bool {
        finishPendingHistory()
        guard permitsEditing, !isReplayingHistory, compositionMutationDepth == 0, nativeOperationDepth == 0,
              !isComposing, !textView.hasMarkedText(), editorUndoManager.groupingLevel == 0,
              forward ? historyCanRedo : historyCanUndo else { return false }
        let edit = historyEdits[forward ? historyCursor : historyCursor - 1]
        do {
            let text = try edit.applying(to: document.text, format: document.baseline.format, forward: forward)
            var updated = document; _ = try updated.replaceText(text)
            isReplayingHistory = true
            isReconcilingBaseline = true
            mutationAdmissionPaused = true
            editorUndoManager.setHistoryAllowed(false)
            textView.isEditable = false
            defer {
                isReplayingHistory = false
                if clearAfterHistoryReplay {
                    clearAfterHistoryReplay = false
                    clearTypedHistory()
                }
                isReconcilingBaseline = false
                if disposeAfterBaselineReconciliation {
                    disposeAfterBaselineReconciliation = false
                    dispose()
                } else {
                    mutationAdmissionPaused = isEditingSuspended
                    textView.isEditable = permitsEditing
                    updateUndoAvailability()
                }
            }
            invalidateCompletion()
            textView.textStorage?.replaceCharacters(in: NSRange(location: 0, length: (textView.string as NSString).length), with: text)
            document = updated
            try restoreSelection(forward ? edit.afterSelection : edit.beforeSelection)
            historyCursor += forward ? 1 : -1
            presentation?.updateCursor()
            changedRecovery()
            return true
        } catch { recoveryUnavailable = true; _ = reject(error); return false }
    }

    var selectedRange: NSRange { textView.selectedRange() }
    var nativeUndoManager: UndoManager? { isClosed ? nil : editorUndoManager }
    /// Payload-free state for diagnosing refused native replay/recovery without changing its admission.
    var historyDiagnosticState: String {
        "closed=\(isClosed) disposing=\(isDisposing) editableMode=\(mode == .editable) editing=\(permitsEditing) " +
        "composing=\(isComposing) marked=\(textView.hasMarkedText()) " +
        "compositionDepth=\(compositionMutationDepth) operationDepth=\(nativeOperationDepth) grouping=\(editorUndoManager.groupingLevel) " +
        "delegateGroup=\(delegateOwnsUndoGroup) pending=\(pendingHistory != nil) replaying=\(isReplayingHistory) " +
        "reconciling=\(isReconcilingBaseline) unavailable=\(recoveryUnavailable) untracked=\(editorUndoManager.hasUntrackedActions) " +
        "cursor=\(historyCursor) count=\(historyEdits.count) registration=\(editorUndoManager.isUndoRegistrationEnabled) " +
        "canUndo=\(editorUndoManager.canUndo) canRedo=\(editorUndoManager.canRedo) " +
        "textMatches=\(document.text.utf8.elementsEqual(textView.string.utf8))"
    }
    /// Native language services observe committed text only. This gate also
    /// closes during reentrant baseline publication and marked-text mutations.
    var permitsLanguageServiceRequests: Bool {
        permitsEditing && compositionMutationDepth == 0 && !isComposing && !textView.hasMarkedText()
    }
    /// Command presentation observes `completionFocusRevision`; invocation also
    /// resamples the exact AppKit responder and attachment before proceeding.
    var canCompleteCode: Bool {
        _ = completionFocusRevision
        guard permitsLanguageServiceRequests, attachmentID != nil,
              let host = mountedHost, !host.isHiddenOrHasHiddenAncestor,
              scrollView.superview === host, let window = host.window else { return false }
        return window.isKeyWindow && window.firstResponder === textView && textView.window === window
    }

    @discardableResult
    func completeCode(isCurrent: () -> Bool) -> Bool {
        guard canCompleteCode, isCurrent(), canCompleteCode else { return false }
        textView.complete(nil)
        return true
    }
    /// Captures both model identity and the exact native attachment before a
    /// prompt temporarily takes keyboard focus away from the editor.
    func captureGoToLineTarget() -> NativeEditorGoToLineTarget? {
        guard canCompleteCode, let attachmentID, let host = mountedHost,
              let window = host.window, window.attachedSheet == nil,
              textView.string == document.text else { return nil }
        let text = document.text
        let index = NativeEditorLineIndex(text as NSString)
        let location = min(max(0, selectedRange.location), (text as NSString).length)
        return NativeEditorGoToLineTarget(
            session: self, host: host, window: window, attachmentID: attachmentID,
            documentID: document.id, documentRevision: document.revision,
            text: text, lineStarts: index.starts, initialLine: index.line(at: location) + 1
        )
    }

    /// Called after the sheet ends. This method never establishes focus; the
    /// exact captured editor must own key focus when navigation is invoked.
    @discardableResult
    func goToLine(_ line: Int, target: NativeEditorGoToLineTarget,
                  isCurrent: () -> Bool) -> Bool {
        guard matchesGoToLineTarget(target), (1...target.lineCount).contains(line),
              isCurrent(), matchesGoToLineTarget(target) else { return false }
        invalidateCompletion()
        guard isCurrent(), matchesGoToLineTarget(target) else { return false }
        let range = NSRange(location: target.lineStarts[line - 1], length: 0)
        textView.setSelectedRange(range)
        guard isCurrent(), matchesGoToLineTarget(target), selectedRange == range else { return false }
        textView.scrollRangeToVisible(range)
        return selectedRange == range && isCurrent() && matchesGoToLineTarget(target)
    }

    /// AppKit normally restores a sheet's parent as key. Headless hosts can
    /// transiently leave no key window; restore only the exact still-current
    /// origin while the app is active and no other window owns key focus.
    @discardableResult
    func restoreGoToLineOriginIfUnowned(target: NativeEditorGoToLineTarget,
                                        isCurrent: () -> Bool) -> Bool {
        guard NSApp.isActive, NSApp.keyWindow == nil,
              matchesGoToLineTarget(target, requiresKeyEditor: false), isCurrent(),
              NSApp.isActive, NSApp.keyWindow == nil,
              matchesGoToLineTarget(target, requiresKeyEditor: false),
              let window = target.window, NSApp.mainWindow === window,
              window.isVisible, window.attachedSheet == nil,
              window.firstResponder === textView else { return false }
        window.makeKey()
        return isCurrent() && matchesGoToLineTarget(target)
    }

    private func matchesGoToLineTarget(_ target: NativeEditorGoToLineTarget) -> Bool {
        matchesGoToLineTarget(target, requiresKeyEditor: true)
    }

    private func matchesGoToLineTarget(_ target: NativeEditorGoToLineTarget,
                                       requiresKeyEditor: Bool) -> Bool {
        guard permitsLanguageServiceRequests, target.session === self,
              target.host === mountedHost, target.window === mountedHost?.window,
              target.attachmentID == attachmentID,
              target.documentID == document.id,
              target.documentRevision == document.revision,
              target.text == document.text, textView.string == target.text,
              let host = mountedHost, !host.isHiddenOrHasHiddenAncestor,
              scrollView.superview === host, let window = target.window,
              textView.window === window else { return false }
        return !requiresKeyEditor || (window.isKeyWindow && window.firstResponder === textView)
    }
    var languageServiceGeneration: UInt64 { completionGeneration }
    /// Navigation does not edit text or acquire focus in a different window.
    /// Revalidate after AppKit callbacks before selecting or scrolling a range.
    @discardableResult
    func revealLanguageServiceDiagnostic(_ range: NSRange, isCurrent: () -> Bool) -> Bool {
        guard permitsLanguageServiceRequests, isCurrent(),
              Self.isValid(range, in: textView.string as NSString) else { return false }
        invalidateCompletion()
        guard permitsLanguageServiceRequests, isCurrent(),
              Self.isValid(range, in: textView.string as NSString) else { return false }
        textView.setSelectedRange(range)
        guard permitsLanguageServiceRequests, isCurrent() else { return false }
        textView.scrollRangeToVisible(range)
        return permitsLanguageServiceRequests && isCurrent()
    }
    /// Select now, then scroll once the retained text system has a usable native
    /// viewport. New documents can be admitted before SwiftUI mounts their host.
    @discardableResult
    func revealSourceLine(_ line: Int, isCurrent: @escaping () -> Bool) -> Bool {
        cancelPendingSourceLineScroll()
        guard permitsLanguageServiceRequests, isCurrent(), textView.string == document.text else { return false }
        let revision = document.revision
        let index = NativeEditorLineIndex(document.text as NSString)
        guard line > 0, line <= index.starts.count else { return false }
        let range = NSRange(location: index.starts[line - 1], length: 0)
        invalidateCompletion()
        guard permitsLanguageServiceRequests, isCurrent(), document.revision == revision else { return false }
        textView.setSelectedRange(range)
        guard permitsLanguageServiceRequests, isCurrent(), document.revision == revision,
              selectedRange == range else { return false }
        let id = UUID()
        sourceLineRequestID = id
        pendingSourceLineScroll = PendingSourceLineScroll(id: id, revision: revision, range: range, isCurrent: isCurrent)
        if let attachmentID { resumePendingSourceLineScroll(attachmentID: attachmentID) }
        return isCurrent() && document.revision == revision && selectedRange == range
    }

    /// Mount/layout callbacks are the only retry path; no polling or focus change.
    /// A request is consumed before layout callbacks and cannot overwrite a newer
    /// request, an edit, a changed selection, or another native attachment.
    func resumePendingSourceLineScroll(attachmentID: UUID) {
        guard let pending = pendingSourceLineScroll else { return }
        guard permitsLanguageServiceRequests, pending.isCurrent(),
              document.revision == pending.revision, selectedRange == pending.range else {
            if pendingSourceLineScroll?.id == pending.id { cancelPendingSourceLineScroll() }
            return
        }
        guard self.attachmentID == attachmentID, let host = mountedHost,
              !host.isHiddenOrHasHiddenAncestor, let window = host.window,
              scrollView.superview === host, host.bounds.width > 0, host.bounds.height > 0,
              scrollView.contentView.bounds.width > 0, scrollView.contentView.bounds.height > 0,
              let container = textView.textContainer, container.containerSize.width > 0,
              pendingSourceLineScroll?.id == pending.id else { return }
        pendingSourceLineScroll = nil
        let current = { [self] in
            permitsLanguageServiceRequests && sourceLineRequestID == pending.id && pending.isCurrent() &&
                document.revision == pending.revision && selectedRange == pending.range &&
                self.attachmentID == attachmentID && mountedHost === host && host.window === window &&
                !host.isHiddenOrHasHiddenAncestor && scrollView.superview === host
        }
        guard current() else { return }
        textView.layoutManager?.ensureLayout(for: container)
        guard current() else { return }
        textView.scrollRangeToVisible(pending.range)
    }

    private func cancelPendingSourceLineScroll() {
        pendingSourceLineScroll = nil
        sourceLineRequestID = nil
    }

    /// A workspace owner supplies an already-attached document. This does not
    /// launch a service, attach a path or create project authority.
    @discardableResult
    func bindLanguageService(_ documents: NativeLanguageServiceDocuments?, documentID: UUID?) -> Bool {
        dismissSemanticCompletion()
        endSnippetNavigation()
        languageDocuments = nil; languageDocumentID = nil
        guard let documents, let documentID, documents.isAttached(documentID, to: self) else { return false }
        languageDocuments = documents; languageDocumentID = documentID
        return true
    }
    /// Handles an explicit native Complete command; lexical completion remains
    /// the fallback when no current semantic document has been bound.
    @discardableResult
    func requestSemanticCompletion() -> Bool {
        // A new completion request terminates the previous completion's
        // placeholder navigation, admitted or not. This is the only semantic
        // request entry and the text view calls it before its lexical fallback,
        // so one teardown here covers every Complete invocation. Selection,
        // text, revision, undo and popup key priority are untouched.
        endSnippetNavigation()
        guard permitsLanguageServiceRequests, let window = textView.window,
              window.isKeyWindow, window.firstResponder === textView,
              let documents = languageDocuments, let documentID = languageDocumentID,
              documents.isAttached(documentID, to: self) else { return false }
        dismissSemanticCompletion()
        guard documents.requestCompletion(documentID) else { return false }
        let requestID = UUID(); semanticRequestID = requestID
        // Observe the invocation from admission, including while its reply is
        // pending. Checking current focus alone cannot detect switching away
        // and back to this same responder before a late reply arrives.
        semanticWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.semanticRequestID == requestID else { return }
                self.completionDidInvalidate()
            }
        }
        semanticRequest = Task { [weak self, weak documents] in
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            var shownReportID: UUID?
            defer {
                if let self, self.semanticRequestID == requestID {
                    self.dismissSemanticCompletion()
                }
            }
            while !Task.isCancelled, ContinuousClock.now < deadline {
                // Explicit invalidation closes UI immediately. One poll for
                // this user invocation joins results and observes revocation;
                // edits never create their own polling Tasks.
                guard let self, let documents, self.semanticRequestID == requestID,
                      self.permitsLanguageServiceRequests,
                      self.textView.window?.isKeyWindow == true,
                      self.textView.window?.firstResponder === self.textView,
                      documents.isAttached(documentID, to: self) else { break }
                if let report = documents.completions(documentID) {
                    if shownReportID == nil {
                        guard !report.items.isEmpty, let window = self.textView.window, window.isKeyWindow else { break }
                        let screenRect = self.textView.firstRect(forCharacterRange: self.selectedRange, actualRange: nil)
                        let rect = self.textView.convert(window.convertFromScreen(screenRect), from: nil)
                        guard self.semanticRequestID == requestID,
                              documents.completions(documentID)?.id == report.id else { break }
                        let presented = self.semanticPopup.present(labels: report.items.map(\.label), truncated: report.truncated,
                            relativeTo: rect, in: self.textView, onAccept: { [weak self, weak documents, reportID = report.id] index in
                                guard let self, let documents, self.semanticRequestID == requestID,
                                      self.languageDocuments === documents, self.languageDocumentID == documentID else { return }
                                self.dismissSemanticCompletion()
                                _ = documents.applyCompletion(documentID, reportID: reportID, itemIndex: index)
                            }, onDismiss: { [weak self] in self?.dismissSemanticCompletion() })
                        guard presented else { break }
                        shownReportID = report.id
                    } else if shownReportID != report.id || !self.semanticPopup.isVisible { break }
                } else if shownReportID != nil { break }
                if case .unavailable = documents.state(documentID) { break }
                do { try await Task.sleep(for: .milliseconds(30)) } catch { break }
            }
        }
        return true
    }
    private func dismissSemanticCompletion() {
        semanticRequestID = nil
        semanticRequest?.cancel(); semanticRequest = nil
        if let semanticWindowObserver { NotificationCenter.default.removeObserver(semanticWindowObserver) }
        semanticWindowObserver = nil
        semanticPopup.dismiss()
    }
    func configureLanguage(fileName: String) {
        guard !isClosed else { return }
        let language = NativeEditorLanguage.filename(fileName)
        if presentation?.language != language { invalidateCompletion() }
        if languageName != language.rawValue { languageName = language.rawValue }
        presentation?.configure(language: language)
    }
    func makeCompletionInvocation() -> CompletionInvocation? {
        guard permitsEditing, compositionMutationDepth == 0, !isComposing,
              !textView.hasMarkedText(), let presentation else { return nil }
        let text = textView.string as NSString
        guard let result = NativeEditorCompletion.suggestions(in: text,
            selection: textView.selectedRange(), language: presentation.language) else { return nil }
        return CompletionInvocation(result: result, prefix: text.substring(with: result.range),
            language: presentation.language, generation: completionGeneration, revision: document.revision)
    }
    func permitsCompletion(_ invocation: CompletionInvocation, expectedRevision: UInt64) -> Bool {
        permitsEditing && compositionMutationDepth == 0 && !isComposing && !textView.hasMarkedText() &&
            invocation.generation == completionGeneration && invocation.language == presentation?.language &&
            invocation.revision <= expectedRevision && document.revision == expectedRevision
    }
    func completionDidBegin(_ invocation: CompletionInvocation) -> Bool {
        permitsCompletion(invocation, expectedRevision: invocation.revision)
    }
    func completionWillInsert(_ invocation: CompletionInvocation, expectedRevision: UInt64) -> Bool {
        permitsCompletion(invocation, expectedRevision: expectedRevision)
    }
    func completionDidInsert(isFinal: Bool) {
        guard isFinal else { return }
        completionGeneration &+= 1
    }
    func completionDidInvalidate() {
        dismissSemanticCompletion()
        // Covers selection changes, text changes, composition, suspension,
        // reconciliation, focus loss, a new completion and disposal, because
        // each already funnels here.
        if snippetSuppressionDepth == 0 { endSnippetNavigation() }
        completionGeneration &+= 1
    }
    func textViewDidChangeSelection(_ notification: Notification) {
        guard notification.object as? NSTextView === textView, !isClosed else { return }
        cancelPendingSourceLineScroll()
        if !textView.isApplyingCompletionMutation {
            // Completion invalidation is unchanged. Only navigation teardown is
            // held back for the caret movement that belongs to an admitted
            // in-placeholder edit, or for a caret still inside that argument;
            // any other selection change ends navigation.
            if pendingSnippetEdit != nil || snippetSelectionIsInsideActivePlaceholder() {
                withSnippetSuppression { invalidateCompletion() }
            } else {
                invalidateCompletion()
            }
        }
        presentation?.updateCursor()
        if !isReplayingHistory { changedRecovery() }
    }
    var permitsEditing: Bool { !isClosed && !isEditingSuspended && !mutationAdmissionPaused && !isReconcilingBaseline && mode == .editable }

    /// Synchronous data application only. The retained native caller must first
    /// authenticate and consume the exact T6 result; this seam creates no receipt.
    /// Active marked text remains untouched and will commit against the new
    /// baseline. Current text, revision, selection, control and history survive.
    @discardableResult
    func reconcileSubmittedBaseline(
        documentID: UUID,
        expectedBaselineByteCount: Int,
        expectedBaselineSHA256: String,
        expectedSource: EditorSourceBinding,
        submitted: EditorTextSnapshot,
        committedFileIdentity: ProjectFileIdentity
    ) -> Bool {
        guard !isClosed, !isDisposing, !isReconcilingBaseline,
              !isChangingEditingSuspension, compositionMutationDepth == 0,
              mode == .editable else { return false }
        var updated = document
        guard updated.reconcileSubmittedBaseline(documentID: documentID,
            expectedBaselineByteCount: expectedBaselineByteCount,
            expectedBaselineSHA256: expectedBaselineSHA256, expectedSource: expectedSource,
            submitted: submitted, committedFileIdentity: committedFileIdentity) else { return false }
        let beforeRevision = recoveryRevision
        // Install before publication; an unrelated callback clears this proof and cannot be absorbed later.
        verifiedBaselineRefresh = beforeRevision < UInt64.max ? (beforeRevision, beforeRevision + 1) : nil
        invalidateCompletion()
        // Validate before publication, then close reentrant mutation and replay
        // routes while Observation still exposes the old document in will-set.
        isReconcilingBaseline = true
        mutationAdmissionPaused = true
        editorUndoManager.setHistoryAllowed(false)
        defer {
            isReconcilingBaseline = false
            if disposeAfterBaselineReconciliation {
                disposeAfterBaselineReconciliation = false
                dispose()
            } else {
                mutationAdmissionPaused = isEditingSuspended
                textView.isEditable = permitsEditing
                updateUndoAvailability()
            }
        }
        document = updated
        changedRecovery(verifiedBaselineFrom: beforeRevision)
        return true
    }

    var canBeginAgentMutationHold: Bool {
        !isClosed && !isDisposing && !isReconcilingBaseline && !isChangingEditingSuspension &&
            compositionMutationDepth == 0 && !isComposing && !textView.hasMarkedText()
    }

    /// Authenticated owner-only transaction: the global hold stays closed while
    /// native text and baseline advance together. Undo restores text, never disk.
    func reconcileAgentReplacement(expected: EditorDocument, submitted: EditorTextSnapshot,
                                   committedIdentity: ProjectFileIdentity) -> Bool {
        guard isEditingSuspended, !isClosed, !isDisposing, !isReconcilingBaseline,
              !isChangingEditingSuspension, compositionMutationDepth == 0, !isComposing,
              !textView.hasMarkedText(), mode == .editable, editorUndoManager.groupingLevel == 0,
              document.id == expected.id, document.revision == expected.revision,
              document.source == expected.source, document.baseline == expected.baseline,
              !document.isModified, let source = expected.source,
              document.text.utf8.elementsEqual(textView.string.utf8) else { return false }
        var updated = document
        guard updated.reconcileSubmittedBaseline(documentID: expected.id,
            expectedBaselineByteCount: expected.baseline.bytes.count,
            expectedBaselineSHA256: ProjectFileWriteRecoveryStore.sha256(expected.baseline.bytes),
            expectedSource: source, submitted: submitted, committedFileIdentity: committedIdentity) else { return false }
        do { _ = try updated.replaceText(submitted.text) } catch { return false }
        let changed = !document.text.utf8.elementsEqual(updated.text.utf8)
        let charge = ((document.text as NSString).length + (updated.text as NSString).length) * 2 + Self.undoBookkeepingBytes
        guard !changed || logicalUndoBytes <= Self.maximumLogicalUndoBytes - charge else { return false }
        if changed { logicalUndoBytes += charge }
        applyAgentDocument(updated, selection: selectedRange, recordingUndo: changed)
        return !isClosed && document.source == updated.source && document.baseline == submitted
    }

    private func applyAgentDocument(_ updated: EditorDocument, selection: NSRange, recordingUndo: Bool) {
        let oldText = document.text, oldSelection = try? captureSelection()
        invalidateCompletion()
        isReconcilingBaseline = true
        mutationAdmissionPaused = true
        editorUndoManager.setHistoryAllowed(false)
        textView.isEditable = false
        defer {
            isReconcilingBaseline = false
            if disposeAfterBaselineReconciliation {
                disposeAfterBaselineReconciliation = false
                dispose()
            } else {
                mutationAdmissionPaused = isEditingSuspended
                textView.isEditable = permitsEditing
                updateUndoAvailability()
            }
        }
        textView.breakUndoCoalescing()
        // Storage mutation deliberately avoids reopening the native input gate.
        textView.textStorage?.replaceCharacters(in: NSRange(location: 0, length: (textView.string as NSString).length),
                                                with: updated.text)
        document = updated
        let length = (updated.text as NSString).length
        let location = min(selection.location, length)
        textView.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
        if recordingUndo, let oldSelection {
            do {
                try appendHistory(.capture(action: .agentEdit, before: oldText, after: updated.text,
                    beforeSelection: oldSelection, afterSelection: captureSelection()))
            } catch { recoveryUnavailable = true }
        } else if recordingUndo { recoveryUnavailable = true }
        changedRecovery()
        presentation?.updateCursor()
        textView.breakUndoCoalescing()
    }

    func reportAgentMutationConflict() {
        statusMessage = "The agent changed this file, or its final state could not be verified. Your editor text and Undo history were preserved as a detached copy. Export Edited Copy to keep your work, then reopen the file to inspect disk contents."
    }

    /// Adopt a verified newly-created source without resetting revision, text,
    /// selection, composition or undo. Newer edits remain dirty against the
    /// submitted snapshot just as they do after ordinary source-save receipts.
    @discardableResult
    func adoptCreatedSource(documentID: UUID, submitted: EditorTextSnapshot,
                            source: EditorSourceBinding) -> Bool {
        adoptCreatedBaseline(documentID: documentID, submitted: submitted, source: source)
    }

    @discardableResult
    func adoptCreatedCopy(documentID: UUID, submitted: EditorTextSnapshot,
                          expectedSource: EditorSourceBinding?) -> Bool {
        adoptCreatedBaseline(documentID: documentID, submitted: submitted, source: expectedSource, detachedCopy: true)
    }

    private func adoptCreatedBaseline(documentID: UUID, submitted: EditorTextSnapshot,
                                      source: EditorSourceBinding?, detachedCopy: Bool = false) -> Bool {
        guard !isClosed, !isDisposing, !isReconcilingBaseline,
              !isChangingEditingSuspension, compositionMutationDepth == 0,
              mode == .editable else { return false }
        var updated = document
        if detachedCopy {
            guard updated.adoptCreatedCopy(documentID: documentID, submitted: submitted, expectedSource: source) else { return false }
        } else {
            guard let source, updated.adoptCreatedSource(documentID: documentID, submitted: submitted, source: source) else { return false }
        }
        let beforeRevision = recoveryRevision
        verifiedBaselineRefresh = beforeRevision < UInt64.max ? (beforeRevision, beforeRevision + 1) : nil
        invalidateCompletion()
        isReconcilingBaseline = true
        mutationAdmissionPaused = true
        editorUndoManager.setHistoryAllowed(false)
        defer {
            isReconcilingBaseline = false
            if disposeAfterBaselineReconciliation {
                disposeAfterBaselineReconciliation = false
                dispose()
            } else {
                mutationAdmissionPaused = isEditingSuspended
                textView.isEditable = permitsEditing
                updateUndoAvailability()
            }
        }
        document = updated
        changedRecovery(verifiedBaselineFrom: beforeRevision)
        return !isClosed
    }

    /// Reversible close/quit hold. Existing composition is not discarded; close
    /// preparation must reject it before the owner begins an accepted drain.
    func suspendEditing(_ suspended: Bool) {
        if suspended { cancelPendingSourceLineScroll() }
        guard !isClosed, !isDisposing, !isChangingEditingSuspension else { return }
        invalidateCompletion()
        isChangingEditingSuspension = true
        defer { isChangingEditingSuspension = false }
        // Observation callbacks run before the tracked setter completes. Close
        // every mutation route first, including a previously retained manager,
        // and keep the private gate shut throughout freeze and thaw publication.
        mutationAdmissionPaused = true
        editorUndoManager.setHistoryAllowed(false)
        textView.isEditable = false
        isEditingSuspended = suspended
        mutationAdmissionPaused = suspended
        textView.isEditable = permitsEditing
        updateUndoAvailability()
    }

    func select(range: NSRange) throws {
        guard !isClosed else { throw NativeEditorError.closed }
        guard Self.isValid(range, in: textView.string as NSString) else { throw NativeEditorError.invalidRange }
        if textView.selectedRanges == [NSValue(range: range)], textView.selectionAffinity == .upstream,
           textView.selectionGranularity == .selectByCharacter { return }
        invalidateCompletion()
        textView.setSelectedRange(range)
    }

    /// An ordinary editor command, using the same native validation, undo and
    /// change notifications as typing. Updating a host never calls this method.
    @discardableResult
    func insertLanguageServiceCompletion(_ value: NativeLanguageServicePresentation.Completion,
                                        expectedRevision: UInt64, expectedGeneration: UInt64,
                                        expectedSelection: NSRange) -> Bool {
        guard permitsLanguageServiceRequests, document.revision == expectedRevision,
              completionGeneration == expectedGeneration, selectedRange == expectedSelection,
              expectedSelection.length == 0,
              value.insertText.utf8.count <= 8 * 1024,
              !value.insertText.contains("\0"), !value.insertText.contains("<#"),
              !value.insertText.contains("#>"), value.placeholders.count <= 32 else { return false }
        let original = document
        let native = textView.string as NSString
        let insertion = value.insertText as NSString
        guard document.text.utf8.elementsEqual(textView.string.utf8),
              Self.isValid(value.range, in: native) else { return false }
        var priorEnd = 0
        for placeholder in value.placeholders {
            guard Self.isValid(placeholder, in: insertion), placeholder.location >= priorEnd else { return false }
            priorEnd = placeholder.location + placeholder.length
        }
        let proposedText = native.replacingCharacters(in: value.range, with: value.insertText)
        var proposed = document
        do {
            guard try proposed.replaceText(proposedText) else { return false }
        } catch { return false }

        // The ordinary text delegate remains responsible for admission, byte
        // limits, notifications and the single undo group. No direct storage or
        // Core-document mutation bypasses that path.
        lastRejectedError = nil
        guard beginNativeTextOperation() else { return false }
        defer { endNativeTextOperation() }
        textView.breakUndoCoalescing()
        defer {
            textView.breakUndoCoalescing()
            updateUndoAvailability()
        }
        textView.insertText(value.insertText, replacementRange: value.range)
        guard lastRejectedError == nil, document.id == original.id,
              document.revision == proposed.revision, document.source == original.source,
              document.text.utf8.elementsEqual(proposedText.utf8) else { return false }
        // Normalized placeholders are ordinary inserted text. Select the first
        // argument for editing; subsequent Tab navigation is separate UI work.
        if permitsLanguageServiceRequests {
            let relative = value.placeholders.first ?? NSRange(location: insertion.length, length: 0)
            try? select(range: NSRange(location: value.range.location + relative.location, length: relative.length))
            // Started after that selection so its own invalidation cannot end
            // navigation. This adds no edit, revision change or undo entry.
            if !value.placeholders.isEmpty {
                beginSnippetNavigation(
                    placeholders: value.placeholders.map {
                        NSRange(location: value.range.location + $0.location, length: $0.length)
                    },
                    insertionEnd: value.range.location + insertion.length)
            }
        }
        return true
    }

    /// Replace a whole buffer through the ordinary native edit/undo path.
    func replaceText(_ text: String) throws {
        guard !isClosed else { throw NativeEditorError.closed }
        guard mode == .editable else { throw NativeEditorError.readOnly }
        guard !isEditingSuspended, !mutationAdmissionPaused, !isReconcilingBaseline else { throw NativeEditorError.editingSuspended }
        guard compositionMutationDepth == 0, !isComposing, !textView.hasMarkedText() else {
            statusMessage = "Finish text composition before replacing this buffer."
            throw NativeEditorError.compositionInProgress
        }
        var proposed = document
        do {
            guard try proposed.replaceText(text) else { return }
        } catch {
            _ = reject(error)
            throw error
        }
        lastRejectedError = nil
        guard beginNativeTextOperation() else { throw NativeEditorError.editingSuspended }
        defer { endNativeTextOperation() }
        textView.breakUndoCoalescing()
        defer {
            textView.breakUndoCoalescing()
            updateUndoAvailability()
        }
        textView.insertText(text, replacementRange: NSRange(location: 0, length: (textView.string as NSString).length))
        if let lastRejectedError { throw lastRejectedError }
        guard Data(document.text.utf8) == Data(text.utf8) else { throw NativeEditorError.rejectedEdit }
    }

    func prepareForClose() -> EditorCloseIntent? {
        finishPendingHistory()
        guard !isClosed, !isDisposing else {
            #if FUSION_OFFLINE_QA_PROFILE
            NSLog("Fusion native close lifecycle refused %@", historyDiagnosticState)
            #endif
            return nil
        }
        guard compositionMutationDepth == 0, !isComposing, !textView.hasMarkedText() else {
            #if FUSION_OFFLINE_QA_PROFILE
            NSLog("Fusion native close composition refused %@", historyDiagnosticState)
            #endif
            statusMessage = "Finish text composition before closing this buffer."
            return nil
        }
        guard nativeOperationDepth == 0, editorUndoManager.groupingLevel == 0,
              pendingHistory == nil, !isReplayingHistory, !isReconcilingBaseline,
              !recoveryUnavailable, !editorUndoManager.hasUntrackedActions else {
            #if FUSION_OFFLINE_QA_PROFILE
            NSLog("Fusion native close history refused %@", historyDiagnosticState)
            #endif
            return nil
        }
        return document.makeCloseIntent()
    }

    @discardableResult func undo() -> Bool {
        guard permitsEditing, compositionMutationDepth == 0, nativeOperationDepth == 0, !isComposing, !textView.hasMarkedText(), editorUndoManager.groupingLevel == 0,
              editorUndoManager.canUndo else { return false }
        invalidateCompletion()
        textView.breakUndoCoalescing()
        editorUndoManager.undo()
        commitNativeText()
        updateUndoAvailability()
        return true
    }

    @discardableResult func redo() -> Bool {
        guard permitsEditing, compositionMutationDepth == 0, nativeOperationDepth == 0, !isComposing, !textView.hasMarkedText(), editorUndoManager.groupingLevel == 0,
              editorUndoManager.canRedo else { return false }
        invalidateCompletion()
        textView.breakUndoCoalescing()
        editorUndoManager.redo()
        commitNativeText()
        updateUndoAvailability()
        return true
    }

    /// Uses only this attachment's responder chain; never a global key window.
    var canShowFind: Bool {
        !isClosed && mountedHost?.window != nil && mountedHost?.isHiddenOrHasHiddenAncestor == false && scrollView.superview === mountedHost
    }

    @discardableResult func showFind() -> Bool {
        guard canShowFind, let host = mountedHost, let window = host.window else { return false }
        // Establish the document as the find interface's origin even when Find
        // was invoked from a toolbar while a chat composer still had focus.
        guard window.makeFirstResponder(textView), !isClosed, mountedHost === host,
              host.window === window, scrollView.superview === host else { return false }
        let item = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView.performTextFinderAction(item)
        return true
    }

    /// Transfer is intentional: SwiftUI may make a replacement before it
    /// dismantles the old host. Only the exact latest attachment can detach it.
    func mount(in host: NativeEditorMountView, attachmentID: UUID) {
        guard !isClosed, let order = host.creationOrder, order >= latestHostOrder else { return }
        if mountedHost === host, self.attachmentID == attachmentID { return }
        isChangingAttachment = true
        stopObservingCompletionWindow()
        scrollView.removeFromSuperview()
        mountedHost = host
        self.attachmentID = attachmentID
        latestHostOrder = order
        textView.didAcquireFocus = { [weak self] in self?.recordNativeFocus(attachmentID: attachmentID) }
        scrollView.didCloseFindBar = { [weak self, weak host] in
            guard let window = host?.window else { return }
            // AppKit's Done action and SwiftUI's fallback focus must settle
            // first. The attachment token prevents a late callback from
            // reaching another tab, pane replacement or closed session.
            DispatchQueue.main.async { [weak self, weak host, weak window] in
                guard let self, let host, let window, host.window === window, self.mountedHost === host,
                      self.attachmentID == attachmentID, !self.scrollView.isFindBarVisible else { return }
                _ = self.focus(attachmentID: attachmentID, requestID: UUID())
            }
        }
        scrollView.frame = host.bounds
        scrollView.autoresizingMask = [.width, .height]
        host.addSubview(scrollView)
        if let window = host.window { observeCompletionWindow(window, attachmentID: attachmentID) }
        resizeTextContainer(to: host.bounds.size)
        presentation?.setActive(true)
        isChangingAttachment = false
        resumePendingSourceLineScroll(attachmentID: attachmentID)
        // Publish only after the replacement attachment is fully settled. A
        // synchronous observer may transfer or retire it, so nothing follows.
        completionFocusRevision = UUID()
    }

    func updateBackground(_ color: NSColor, attachmentID: UUID) {
        guard !isClosed, self.attachmentID == attachmentID else { return }
        textView.backgroundColor = color
        scrollView.backgroundColor = color
        scrollView.contentView.backgroundColor = color
        scrollView.verticalRulerView?.needsDisplay = true
    }

    func unmount(attachmentID: UUID) {
        guard self.attachmentID == attachmentID else { return }
        isChangingAttachment = true
        invalidateCompletion()
        stopObservingCompletionWindow()
        scrollView.removeFromSuperview()
        mountedHost = nil
        self.attachmentID = nil
        textView.didAcquireFocus = nil
        scrollView.didCloseFindBar = nil
        presentation?.setActive(false)
        isChangingAttachment = false
        // Publish only after the old attachment is fully dismantled. A
        // synchronous observer may bind its replacement, so nothing follows.
        completionFocusRevision = UUID()
    }

    @discardableResult func focus(attachmentID: UUID, requestID: UUID) -> Bool {
        guard !isClosed, self.attachmentID == attachmentID, lastFocusRequestID != requestID,
              let host = mountedHost, !host.isHiddenOrHasHiddenAncestor, let window = host.window, scrollView.superview === host else { return false }
        guard window.makeFirstResponder(textView), window.firstResponder === textView else { return false }
        lastFocusRequestID = requestID
        return true
    }

    private func recordNativeFocus(attachmentID: UUID) {
        guard !isClosed, !isChangingAttachment, self.attachmentID == attachmentID, let host = mountedHost,
              !host.isHiddenOrHasHiddenAncestor, scrollView.superview === host,
              let window = host.window else { return }
        observeCompletionWindow(window, attachmentID: attachmentID)
        completionFocusRevision = UUID()
        // Observation callbacks can synchronously retire or transfer this host.
        guard !isClosed, self.attachmentID == attachmentID, mountedHost === host,
              host.window === window, !host.isHiddenOrHasHiddenAncestor,
              scrollView.superview === host else { return }
        host.didAcquireNativeFocus()
    }

    func nativeTextDidResignFocus() {
        guard !isChangingAttachment else { return }
        completionFocusRevision = UUID()
    }

    private func observeCompletionWindow(_ window: NSWindow, attachmentID: UUID) {
        guard completionObservedWindow !== window || completionWindowObservers.isEmpty else { return }
        stopObservingCompletionWindow()
        completionObservedWindow = window
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            completionWindowObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: window, queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window, !self.isClosed,
                          self.attachmentID == attachmentID,
                          self.mountedHost?.window === window else { return }
                    self.completionFocusRevision = UUID()
                }
            })
        }
    }

    private func stopObservingCompletionWindow() {
        for observer in completionWindowObservers { NotificationCenter.default.removeObserver(observer) }
        completionWindowObservers.removeAll(keepingCapacity: true)
        completionObservedWindow = nil
    }

    func resize(attachmentID: UUID, to size: NSSize) {
        guard !isClosed, self.attachmentID == attachmentID else { return }
        resizeTextContainer(to: size)
        resumePendingSourceLineScroll(attachmentID: attachmentID)
    }

    func dispose() {
        cancelPendingSourceLineScroll()
        guard !isClosed, !isDisposing else { return }
        // A reentrant close joins the already-claimed synchronous publication;
        // it cannot dispose the old value and then receive a later baseline write.
        if isReconcilingBaseline { disposeAfterBaselineReconciliation = true; return }
        // Close the exact source generation before publishing session closure or
        // dismantling native objects. A commit already admitted through this leaf
        // finishes first; a later commit cannot start.
        fileWriteSourceLiveness?.invalidateAndWait()
        invalidateCompletion()
        isDisposing = true
        mutationAdmissionPaused = true
        editorUndoManager.setHistoryAllowed(false)
        textView.isEditable = false
        isClosed = true
        presentation?.stop()
        if let attachmentID { unmount(attachmentID: attachmentID) }
        scrollView.documentView = nil
        textView.isEditable = false
        textView.delegate = nil
        textView.session = nil
        textView.allowsUndo = false
        textView.discardMarkedTextForDisposal()
        if Data(textView.string.utf8) != Data(document.text.utf8) { textView.string = document.text }
        editorUndoManager.setHistoryAllowed(false)
        if delegateOwnsUndoGroup {
            editorUndoManager.endUndoGrouping()
            delegateOwnsUndoGroup = false
        }
        editorUndoManager.removeAllActions()
        stopObservingCompletionWindow()
        NotificationCenter.default.removeObserver(self)
        logicalUndoBytes = 0
        pendingHistory = nil
        canUndo = false; canRedo = false; isComposing = false
        completionFocusRevision = UUID()
    }

    func undoManager(for view: NSTextView) -> UndoManager? {
        view === textView && permitsEditing ? editorUndoManager : nil
    }

    func textView(_ view: NSTextView, completions words: [String],
                  forPartialWordRange charRange: NSRange,
                  indexOfSelectedItem index: UnsafeMutablePointer<Int>?) -> [String] {
        guard view === textView, let editor = view as? NativeEditorTextView,
              let candidates = editor.activeCompletionCandidates(for: charRange) else { return [] }
        index?.pointee = candidates.isEmpty ? -1 : 0
        return candidates
    }

    func textView(_ view: NSTextView, shouldChangeTextInRanges affectedRanges: [NSValue],
                  replacementStrings: [String]?) -> Bool {
        guard view === textView, permitsEditing else { return false }
        // A refused or unrecorded change leaves no pending adjustment, so the
        // change notification ends navigation rather than trusting stale state.
        pendingSnippetEdit = nil
        guard let replacementStrings else { return true }
        guard replacementStrings.count == affectedRanges.count, !affectedRanges.isEmpty,
              affectedRanges.count <= Self.maximumReplacementRanges else {
            return reject(NativeEditorError.invalidRange)
        }
        let current = textView.string as NSString
        var priorEnd = 0
        var removedBytes = 0
        for (index, value) in affectedRanges.enumerated() {
            let range = value.rangeValue
            guard Self.isValid(range, in: current), index == 0 || range.location >= priorEnd else {
                return reject(NativeEditorError.invalidRange)
            }
            removedBytes += current.substring(with: range).utf8.count
            priorEnd = range.location + range.length
        }
        // All ranges and aggregate UTF-8 bytes are bounded before constructing
        // any combined candidate. Inserted bytes cannot cancel each other out.
        var insertedBytes = 0
        for replacement in replacementStrings {
            let count = replacement.utf8.count
            guard count <= EditorTextLimits.maximumFileBytes - insertedBytes else {
                return reject(EditorTextError.byteLimit)
            }
            insertedBytes += count
        }
        let finalCount = textView.string.utf8.count - removedBytes + insertedBytes
        let bomCount = document.baseline.format == .utf8WithBOM ? 3 : 0
        guard finalCount <= EditorTextLimits.maximumFileBytes - bomCount else {
            return reject(EditorTextError.byteLimit)
        }
        var candidate = String()
        candidate.reserveCapacity(finalCount)
        var consumed = 0
        for (value, replacement) in zip(affectedRanges, replacementStrings) {
            let range = value.rangeValue
            candidate.append(current.substring(with: NSRange(location: consumed, length: range.location - consumed)))
            candidate.append(replacement)
            consumed = range.location + range.length
        }
        candidate.append(current.substring(from: consumed))
        do {
            var checked = document
            _ = try checked.replaceText(candidate)
        } catch { return reject(error) }
        guard Data(candidate.utf8) != Data(textView.string.utf8) else { return false }
        if !editorUndoManager.isUndoing && !editorUndoManager.isRedoing {
            beginPendingHistory()
            let charge = (current.length + (candidate as NSString).length) * 2 + Self.undoBookkeepingBytes
            if logicalUndoBytes > Self.maximumLogicalUndoBytes - charge {
                textView.breakUndoCoalescing()
                editorUndoManager.removeAllActions()
                // Keep the pending operation's original state, including an IME origin.
                let retainedCharge = (pendingHistory?.text.utf16.count ?? current.length) * 2
                    + (candidate as NSString).length * 2 + Self.undoBookkeepingBytes
                logicalUndoBytes = max(charge, retainedCharge)
                pendingHistory?.didResetHistory = true
                statusMessage = Self.undoHistoryResetMessage
            } else {
                logicalUndoBytes += charge
            }
            if editorUndoManager.groupingLevel == 0 {
                textView.breakUndoCoalescing()
                editorUndoManager.beginUndoGrouping()
                delegateOwnsUndoGroup = true
                editorUndoManager.setActionName("Edit")
            }
        }
        if snippet != nil, !editorUndoManager.isUndoing, !editorUndoManager.isRedoing,
           affectedRanges.count == 1, let replacement = replacementStrings.first {
            pendingSnippetEdit = .init(range: affectedRanges[0].rangeValue,
                                       replacementLength: (replacement as NSString).length,
                                       expectedRevision: document.revision)
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        guard let view = notification.object as? NSTextView, view === textView, !isClosed else { return }
        let pending = pendingSnippetEdit
        pendingSnippetEdit = nil
        commitNativeText()
        if let pending, applySnippetEdit(pending) { withSnippetSuppression { invalidateCompletion() } }
        else { invalidateCompletion() }
        closeDelegateUndoGroup()
        finishPendingHistory()
        updateUndoAvailability()
    }

    /// NSTextInputClient can finish marked text without another textDidChange.
    func compositionDidChange() {
        guard !isClosed else { return }
        commitNativeText()
        finishPendingHistory()
        updateUndoAvailability()
    }

    func beginCompositionMutation() {
        guard permitsEditing else { return }
        beginPendingHistory()
        invalidateCompletion()
        // Claim the native operation before Observation publishes its flag.
        // A synchronous observer still sees the old flag and no marked range.
        compositionMutationDepth += 1
        editorUndoManager.setHistoryAllowed(false)
        isComposing = true
    }

    /// A committing insert may first remove marked text inside AppKit. Validate
    /// its whole final proposal before that transient native removal can occur.
    func validateCompositionCommit(_ input: Any, replacementRange: NSRange) -> Bool {
        guard permitsEditing else { return false }
        guard let replacement = (input as? String) ?? (input as? NSAttributedString)?.string else {
            return reject(NativeEditorError.rejectedEdit)
        }
        guard replacement.utf8.count <= EditorTextLimits.maximumFileBytes else { return reject(EditorTextError.byteLimit) }
        let range = replacementRange.location == NSNotFound ? textView.markedRange() : replacementRange
        guard Self.isValid(range, in: textView.string as NSString) else { return reject(NativeEditorError.invalidRange) }
        let candidate = (textView.string as NSString).replacingCharacters(in: range, with: replacement)
        do {
            var checked = document
            _ = try checked.replaceText(candidate)
            return true
        } catch { return reject(error) }
    }

    func endCompositionMutation() {
        guard compositionMutationDepth > 0 else { return }
        compositionMutationDepth -= 1
        // Disposal may happen inside isComposing's will-set observation. Its
        // false publication can then be overwritten by the outer true setter.
        if isClosed { isComposing = false; return }
        compositionDidChange()
    }

    private func commitNativeText() {
        guard compositionMutationDepth == 0 else { return }
        isComposing = textView.hasMarkedText()
        guard !isComposing, !isClosed else { return }
        guard permitsEditing else {
            if Data(textView.string.utf8) != Data(document.text.utf8) {
                textView.string = document.text
                statusMessage = mode == .readOnlySnapshot
                    ? "This preview is read-only. The file has not been changed."
                    : "Editing is paused. The buffer has not changed."
            }
            return
        }
        do {
            if !document.text.utf8.elementsEqual(textView.string.utf8), pendingHistory == nil, !isReplayingHistory {
                recoveryUnavailable = true
            }
            if try document.replaceText(textView.string) { changedRecovery() }
        } catch {
            // A native mutation bypassing validation must never publish invalid
            // text. Drop unusable history, retaining the last validated document.
            textView.string = document.text
            editorUndoManager.removeAllActions()
            logicalUndoBytes = 0
            _ = reject(error)
        }
    }

    private func reject(_ error: any Error) -> Bool {
        lastRejectedError = error
        statusMessage = (error as? EditorTextError) == .byteLimit
            ? "This edit exceeds the 1 MiB text limit."
            : "This edit could not be accepted. The buffer has not changed."
        return false
    }

    private func updateUndoAvailability() {
        let historyAllowed = permitsEditing && compositionMutationDepth == 0 && !isComposing && !textView.hasMarkedText()
        editorUndoManager.setHistoryAllowed(historyAllowed)
        canUndo = historyAllowed && editorUndoManager.canUndo
        canRedo = historyAllowed && editorUndoManager.canRedo
    }

    // MARK: - Semantic completion placeholder navigation

    var hasActiveSnippetPlaceholders: Bool {
        guard let snippet else { return false }
        return isSnippetUsable(snippet)
    }

    /// Tab and Shift-Tab while an accepted completion still has arguments. The
    /// final forward step selects the insertion end and ends navigation. This
    /// changes selection only: no text, revision, dirty state or undo entry.
    @discardableResult
    func advanceSnippetPlaceholder(reverse: Bool) -> Bool {
        guard var session = snippet, isSnippetUsable(session) else { endSnippetNavigation(); return false }
        let text = textView.string as NSString
        guard session.isConsistent(withTextLength: text.length) else { endSnippetNavigation(); return false }
        switch session.advance(reverse: reverse) {
        case .select(let range):
            guard Self.isValid(range, in: text) else { endSnippetNavigation(); return false }
            snippet = session
            var moved = false
            withSnippetSuppression {
                do { try select(range: range); moved = true } catch { moved = false }
            }
            guard moved else { endSnippetNavigation(); return false }
            return true
        case .finish(let range):
            endSnippetNavigation()
            guard Self.isValid(range, in: text) else { return false }
            try? select(range: range)
            return true
        }
    }

    /// Escape: stop navigating without touching text, revision or undo.
    @discardableResult
    func exitSnippetPlaceholders() -> Bool {
        guard snippet != nil else { return false }
        endSnippetNavigation()
        return true
    }

    /// A caret or selection resting inside the active argument, including at its
    /// exact end, belongs to that argument and keeps navigation available.
    private func snippetSelectionIsInsideActivePlaceholder() -> Bool {
        guard let snippet, isSnippetUsable(snippet) else { return false }
        let active = snippet.activeRange
        let selection = textView.selectedRange()
        guard selection.location != NSNotFound, selection.location >= active.location else { return false }
        return selection.length <= active.location + active.length - selection.location
    }

    private func isSnippetUsable(_ session: NativeEditorSnippetNavigation) -> Bool {
        permitsLanguageServiceRequests && snippetSourceIsLive &&
            session.matches(documentID: document.id, source: document.source, revision: document.revision)
    }

    /// Detaching a source invalidates this exact liveness leaf without changing
    /// the retained binding, so consult it directly. A draft has no leaf, and a
    /// requested invalidation is already reason enough to stop navigating.
    private var snippetSourceIsLive: Bool {
        guard let fileWriteSourceLiveness else { return true }
        do { try fileWriteSourceLiveness.validate(); return true } catch { return false }
    }

    private func beginSnippetNavigation(placeholders: [NSRange], insertionEnd: Int) {
        endSnippetNavigation()
        guard permitsLanguageServiceRequests else { return }
        snippet = NativeEditorSnippetNavigation(documentID: document.id, source: document.source,
            revision: document.revision, placeholders: placeholders,
            insertionEnd: insertionEnd, textLength: (textView.string as NSString).length)
    }

    /// Terminal for this navigation. A later stale callback cannot revive it:
    /// only a fresh accepted completion starts navigation again.
    private func endSnippetNavigation() {
        snippet = nil
        pendingSnippetEdit = nil
    }

    private func applySnippetEdit(_ edit: NativeEditorSnippetNavigation.Edit) -> Bool {
        guard var session = snippet, permitsLanguageServiceRequests,
              session.matches(documentID: document.id, source: document.source,
                              revision: edit.expectedRevision),
              session.applying(edit, revision: document.revision,
                               textLength: (textView.string as NSString).length) else { return false }
        snippet = session
        return true
    }

    private func withSnippetSuppression(_ body: () -> Void) {
        snippetSuppressionDepth += 1
        defer { snippetSuppressionDepth -= 1 }
        body()
    }

    private func invalidateCompletion() {
        textView.discardActiveCompletion()
        completionDidInvalidate()
    }

    private func closeDelegateUndoGroup() {
        if delegateOwnsUndoGroup {
            delegateOwnsUndoGroup = false
            editorUndoManager.endUndoGrouping()
        }
    }

    @objc private func historyOperationDidFinish(_ notification: Notification) {
        guard !isClosed else { return }
        commitNativeText()
        updateUndoAvailability()
    }

    private func resizeTextContainer(to size: NSSize) {
        let clip = scrollView.contentView
        // Modern AppKit reserves overlay ruler space through clip insets,
        // rather than reducing contentSize. Wrapping across that inset lets
        // caret scrolling move the first characters underneath the gutter.
        let insets = clip.contentInsets
        let width = max(0, clip.bounds.width - insets.left - insets.right)
        textView.minSize = NSSize(width: 0, height: max(0, size.height))
        textView.setFrameSize(NSSize(width: width, height: max(textView.frame.height, size.height)))
        textView.textContainer?.containerSize.width = max(0, width - textView.textContainerInset.width * 2)
        let constrained = clip.constrainBoundsRect(clip.bounds)
        if abs(constrained.minX - clip.bounds.minX) > 0.5 {
            clip.scroll(to: NSPoint(x: constrained.minX, y: clip.bounds.minY))
            scrollView.reflectScrolledClipView(clip)
        }
    }

    private static func isValid(_ range: NSRange, in text: NSString) -> Bool {
        guard range.location >= 0, range.length >= 0,
              range.location != NSNotFound, range.location <= text.length,
              range.length <= text.length - range.location else { return false }
        func boundary(_ offset: Int) -> Bool {
            guard offset > 0, offset < text.length else { return true }
            let before = text.character(at: offset - 1), after = text.character(at: offset)
            return !(0xD800...0xDBFF).contains(before) || !(0xDC00...0xDFFF).contains(after)
        }
        return boundary(range.location) && boundary(range.location + range.length)
    }
}

/// AppKit or a retained responder reference may invoke the manager directly,
/// bypassing the session's undo()/redo() convenience entry points.
private final class NativeEditorUndoManager: UndoManager {
    @MainActor weak var session: NativeEditorSession?
    private let gate = NSLock()
    private var historyAllowed = true
    private var depth = 0
    private var replayingUndo = false, replayingRedo = false
    override init() {
        super.init()
        super.disableUndoRegistration()
    }
    // AppKit still registers selection actions with allowsUndo=false; only typed history is owned here.
    override func disableUndoRegistration() {}
    override func enableUndoRegistration() {}
    func setHistoryAllowed(_ allowed: Bool) { gate.lock(); historyAllowed = allowed; gate.unlock() }
    private var isAllowed: Bool { gate.lock(); defer { gate.unlock() }; return historyAllowed }
    var hasUntrackedActions: Bool { super.canUndo || super.canRedo }
    override var groupingLevel: Int { gate.lock(); defer { gate.unlock() }; return depth }
    override var isUndoing: Bool { replayingUndo }
    override var isRedoing: Bool { replayingRedo }
    override var canUndo: Bool {
        guard Thread.isMainThread, isAllowed else { return false }
        return MainActor.assumeIsolated { session?.historyCanUndo == true }
    }
    override var canRedo: Bool {
        guard Thread.isMainThread, isAllowed else { return false }
        return MainActor.assumeIsolated { session?.historyCanRedo == true }
    }
    override var undoActionName: String {
        guard Thread.isMainThread else { return "" }
        return MainActor.assumeIsolated { session?.historyActionName(forward: false) ?? "" }
    }
    override var redoActionName: String {
        guard Thread.isMainThread else { return "" }
        return MainActor.assumeIsolated { session?.historyActionName(forward: true) ?? "" }
    }
    override var undoMenuItemTitle: String { undoActionName.isEmpty ? "Undo" : "Undo " + undoActionName }
    override var redoMenuItemTitle: String { redoActionName.isEmpty ? "Redo" : "Redo " + redoActionName }
    override func setActionName(_ actionName: String) {} // Names come only from closed typed actions.
    override func beginUndoGrouping() {
        guard Thread.isMainThread else { return }
        gate.lock(); depth += 1; gate.unlock()
    }
    override func endUndoGrouping() {
        guard Thread.isMainThread else { return }
        gate.lock(); if depth > 0 { depth -= 1 }; let closed = depth == 0; gate.unlock()
        if closed { MainActor.assumeIsolated { session?.finishPendingHistory() } }
    }
    override func removeAllActions() {
        guard Thread.isMainThread else { return }
        super.removeAllActions()
        super.disableUndoRegistration() // Foundation's clear reenables registration.
        MainActor.assumeIsolated { session?.clearTypedHistory() }
    }
    override func undo() { perform(forward: false) }
    override func redo() { perform(forward: true) }
    override func undoNestedGroup() { perform(forward: false) }
    private func perform(forward: Bool) {
        #if FUSION_OFFLINE_QA_PROFILE
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                NSLog("Fusion native history entry forward=%d %@", forward ? 1 : 0, session?.historyDiagnosticState ?? "session=false")
            }
        }
        #endif
        guard Thread.isMainThread, isAllowed, groupingLevel == 0, !replayingUndo, !replayingRedo else {
            #if FUSION_OFFLINE_QA_PROFILE
            NSLog("Fusion native history manager refused")
            #endif
            return
        }
        replayingUndo = !forward; replayingRedo = forward
        defer { replayingUndo = false; replayingRedo = false }
        guard MainActor.assumeIsolated({ session?.replayHistory(forward: forward) == true }) else {
            #if FUSION_OFFLINE_QA_PROFILE
            MainActor.assumeIsolated {
                NSLog("Fusion native history replay refused %@", session?.historyDiagnosticState ?? "session=false")
            }
            #endif
            return
        }
        NotificationCenter.default.post(name: forward ? .NSUndoManagerDidRedoChange : .NSUndoManagerDidUndoChange, object: self)
    }
}
