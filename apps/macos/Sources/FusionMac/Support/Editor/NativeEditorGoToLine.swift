import AppKit
import ObjectiveC

/// An immutable snapshot of the exact native editor attachment that admitted a
/// Go to Line prompt. The prompt may temporarily own keyboard focus, so final
/// navigation validates this identity instead of resolving the active editor.
@MainActor
final class NativeEditorGoToLineTarget {
    weak var session: NativeEditorSession?
    weak var host: NativeEditorMountView?
    weak var window: NSWindow?
    let attachmentID: UUID
    let documentID: UUID
    let documentRevision: UInt64
    let text: String
    let lineStarts: [Int]
    let initialLine: Int

    var lineCount: Int { lineStarts.count }

    init(session: NativeEditorSession, host: NativeEditorMountView, window: NSWindow,
         attachmentID: UUID, documentID: UUID, documentRevision: UInt64,
         text: String, lineStarts: [Int], initialLine: Int) {
        self.session = session
        self.host = host
        self.window = window
        self.attachmentID = attachmentID
        self.documentID = documentID
        self.documentRevision = documentRevision
        self.text = text
        self.lineStarts = lineStarts
        self.initialLine = initialLine
    }
}

/// A short-lived AppKit sheet is the smallest bridge for a menu command that
/// must accept keyboard input while retaining exact native-window ownership.
@MainActor
final class NativeEditorGoToLinePrompt: NSObject, NSTextFieldDelegate {
    static let inputIdentifier = NSUserInterfaceItemIdentifier("go-to-line-input")
    private static var retentionKey: UInt8 = 0

    private let alert = NSAlert()
    private let input = NSTextField(string: "")
    private let target: NativeEditorGoToLineTarget
    private let isCurrent: () -> Bool
    private var acceptedLine: Int?
    private var closeObservers: [NSObjectProtocol] = []
    private var didCleanUp = false
    private weak var presentedSheet: NSWindow?

    private init(target: NativeEditorGoToLineTarget, isCurrent: @escaping () -> Bool) {
        self.target = target
        self.isCurrent = isCurrent
        super.init()
    }

    @discardableResult
    static func present(target: NativeEditorGoToLineTarget,
                        isCurrent: @escaping () -> Bool) -> Bool {
        guard let parent = target.window, target.session != nil,
              parent.isKeyWindow, parent.attachedSheet == nil else { return false }
        let prompt = NativeEditorGoToLinePrompt(target: target, isCurrent: isCurrent)
        return prompt.present(on: parent)
    }

    private func present(on parent: NSWindow) -> Bool {
        guard target.window === parent, parent.isKeyWindow, parent.attachedSheet == nil else { return false }
        alert.alertStyle = .informational
        alert.messageText = "Go to Line"
        alert.informativeText = rangeMessage
        input.identifier = Self.inputIdentifier
        input.placeholderString = "Line number"
        input.stringValue = String(target.initialLine)
        input.alignment = .right
        input.frame = NSRect(x: 0, y: 0, width: 220, height: 24)
        input.delegate = self
        alert.accessoryView = input

        let go = alert.addButton(withTitle: "Go")
        go.keyEquivalent = "\r"
        go.target = self
        go.action = #selector(submit(_:))
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        cancel.target = self
        cancel.action = #selector(cancel(_:))
        validate()

        let sheet = alert.window
        presentedSheet = sheet
        sheet.initialFirstResponder = input
        objc_setAssociatedObject(sheet, &Self.retentionKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        closeObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: parent, queue: .main
        ) { [weak self, weak parent, weak sheet] _ in
            MainActor.assumeIsolated {
                guard let self, let parent, let sheet else { return }
                self.cancelForClosingParent(parent, sheet: sheet)
            }
        })
        closeObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: sheet, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.cleanUp() } })
        alert.beginSheetModal(for: parent) { [weak self] response in self?.didEnd(response) }
        return true
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === input else { return }
        validate()
    }

    @objc private func submit(_ sender: Any?) {
        _ = sender
        guard isExactKeySheet, let line = parsedLine else {
            validate()
            NSSound.beep()
            return
        }
        acceptedLine = line
        endSheet(returnCode: .alertFirstButtonReturn)
    }

    @objc private func cancel(_ sender: Any?) {
        _ = sender
        guard isExactKeySheet else { return }
        acceptedLine = nil
        endSheet(returnCode: .alertSecondButtonReturn)
    }

    private func endSheet(returnCode: NSApplication.ModalResponse) {
        guard let parent = target.window, alert.window.sheetParent === parent else { return }
        parent.endSheet(alert.window, returnCode: returnCode)
    }

    private func didEnd(_ response: NSApplication.ModalResponse) {
        let line = acceptedLine
        acceptedLine = nil
        input.delegate = nil
        input.target = nil
        let session = target.session
        let capturedTarget = target
        let current = isCurrent
        cleanUp()
        // AppKit restores the parent's responder after its completion callback.
        // Defer one main-loop turn; a host that leaves key ownership empty may
        // restore only the exact captured main window before strict navigation.
        if response == .alertFirstButtonReturn, let line, let session {
            DispatchQueue.main.async { [weak session] in
                guard let session else { return }
                _ = session.restoreGoToLineOriginIfUnowned(target: capturedTarget, isCurrent: current)
                _ = session.goToLine(line, target: capturedTarget, isCurrent: current)
            }
        }
    }

    private var isExactKeySheet: Bool {
        guard let parent = target.window else { return false }
        return alert.window.sheetParent === parent && parent.attachedSheet === alert.window &&
            alert.window.isKeyWindow && NSApp.keyWindow === alert.window
    }

    private func cleanUp() {
        guard !didCleanUp else { return }
        didCleanUp = true
        input.delegate = nil
        input.target = nil
        for button in alert.buttons { button.target = nil; button.action = nil }
        for observer in closeObservers { NotificationCenter.default.removeObserver(observer) }
        closeObservers.removeAll(keepingCapacity: false)
        if let presentedSheet {
            objc_setAssociatedObject(presentedSheet, &Self.retentionKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        presentedSheet = nil
    }

    private func cancelForClosingParent(_ parent: NSWindow, sheet: NSWindow) {
        acceptedLine = nil
        if sheet.sheetParent === parent { parent.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
        cleanUp()
        sheet.orderOut(nil)
        sheet.close()
    }

    private var parsedLine: Int? {
        let value = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              value.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }),
              let line = Int(value), (1...target.lineCount).contains(line) else { return nil }
        return line
    }

    private var rangeMessage: String {
        target.lineCount == 1 ? "Enter line 1." : "Enter a line from 1 through \(target.lineCount)."
    }

    private func validate() {
        let value = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            alert.informativeText = rangeMessage
        } else if !value.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }) {
            alert.informativeText = "Enter a whole line number. \(rangeMessage)"
        } else if Int(value) == nil {
            alert.informativeText = "That line number is too large. \(rangeMessage)"
        } else if parsedLine == nil {
            alert.informativeText = "Line must be between 1 and \(target.lineCount)."
        } else {
            alert.informativeText = rangeMessage
        }
        alert.buttons.first?.isEnabled = parsedLine != nil
        alert.layout()
    }
}
