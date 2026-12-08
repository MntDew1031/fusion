import AppKit
import SwiftTerm

/// Retained AppKit renderer. Does not launch or own a process, read files, or
/// interpret output metadata as project authority. One owner per PTY generation.
@MainActor
public final class RetainedTerminalRenderer: NSObject, @preconcurrency TerminalViewDelegate {
    /// Accessibility reads are bounded independently of terminal geometry. A
    /// Unicode scalar is counted as one character so a hostile combining
    /// sequence cannot hide unbounded copied text inside one grapheme cluster.
    public static let maximumAccessibilityLines = 128
    public static let maximumAccessibilityCharacters = 16_384

    public struct Identity: Equatable, Sendable {
        public let session: UUID
        public let generation: UUID
        public init(session: UUID = UUID(), generation: UUID = UUID()) {
            self.session = session; self.generation = generation
        }
    }
    public enum AdmissionError: Error { case stale, sequence, oversized }
    public let identity: Identity
    public var hostView: NSView { terminalView }
    public var isAlternateBuffer: Bool { terminalView.getTerminal().isCurrentBufferAlternate }
    public private(set) var title = "Terminal"
    public private(set) var columns = 80
    public private(set) var rows = 24
    public private(set) var isVisible = true
    public private(set) var isInputEnabled = true
    public private(set) var isDisposed = false
    // Internal typed view is not exposed to the consumer, preventing accidental
    // parser replacement and policy reset through the normal adapter API.
    let terminalView: InputGatedTerminalView
    private var nextOutputSequence: UInt64 = 0
    private var feeding = false
    private var input: ((Identity, Data) -> Void)?
    private var size: ((Identity, Int, Int) -> Void)?
    private var pasteRejected: ((String) -> Void)?
    private var interactionAdmission: () -> Bool = { true }
    private var accessibilityAdmission: () -> Bool = { false }
    private var didFocus: () -> Void = {}

    public init(identity: Identity = .init(),
                input: @escaping (Identity, Data) -> Void,
                size: @escaping (Identity, Int, Int) -> Void,
                pasteRejected: @escaping (String) -> Void = { _ in }) {
        self.identity = identity; self.input = input; self.size = size; self.pasteRejected = pasteRejected
        var options = TerminalOptions(controlPolicy: .embeddedText)
        options.cols = 80; options.rows = 24; options.scrollback = 1_000
        options.enableSixelReported = false; options.kittyImageCacheLimitBytes = 0
        terminalView = InputGatedTerminalView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 480),
            font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), options: options)
        super.init()
        terminalView.owner = self
        terminalView.terminalDelegate = self
        terminalView.nativeForegroundColor = .textColor
        terminalView.nativeBackgroundColor = .textBackgroundColor
        terminalView.applyTerminalAppearance()
        terminalView.optionAsMetaKey = false
        terminalView.setAccessibilityRole(.textArea)
        terminalView.setAccessibilityLabel("Terminal")
        columns = terminalView.getTerminal().cols
        rows = terminalView.getTerminal().rows
    }

    /// Caller retains rejected bytes. No partial feed or stream-byte dropping.
    public func feed(_ bytes: Data, identity: Identity, sequence: UInt64) throws {
        guard !isDisposed, identity == self.identity else { throw AdmissionError.stale }
        guard sequence == nextOutputSequence, nextOutputSequence < UInt64.max else { throw AdmissionError.sequence }
        guard bytes.count <= 65_536 else { throw AdmissionError.oversized }
        nextOutputSequence += 1
        feeding = true
        defer { feeding = false }
        terminalView.feed(byteArray: Array(bytes)[...])
    }

    /// A hide must be declined while IME owns marked text. Hiding never resets
    /// the emulator, its dimensions, the session, or protocol replies.
    @discardableResult
    public func setVisible(_ visible: Bool) -> Bool {
        guard !isDisposed else { return false }
        guard visible || !terminalView.hasMarkedText() else { return false }
        isVisible = visible
        terminalView.isHidden = !visible
        return true
    }

    public var hasMarkedText: Bool { terminalView.hasMarkedText() }

    /// The retained native host supplies current workspace visibility/admission.
    /// Evaluate at actual user input/focus, not just a previous view update.
    public func setInteractionCallbacks(admitUserInput: @escaping () -> Bool,
                                        didFocus: @escaping () -> Void) {
        guard !isDisposed else { return }
        interactionAdmission = admitUserInput; self.didFocus = didFocus
    }

    /// The native mount owns exposure. The renderer does not infer that a
    /// retained view is current merely because its terminal is still alive.
    public func setAccessibilityAdmission(_ admit: @escaping () -> Bool) {
        guard !isDisposed else { return }
        accessibilityAdmission = admit
    }

    public var selectedText: String? {
        guard hasAccessibleViewport, !hasMarkedText else { return nil }
        return terminalView.getSelection()
    }

    public var hasAccessibleViewport: Bool {
        !isDisposed && isVisible && accessibilityAdmission()
    }

    /// Returns only the rows SwiftTerm currently displays (`getLine` is
    /// relative to `yDisp`), never history outside that viewport. The result is
    /// assembled on demand and is not retained by this adapter.
    public func accessibilityViewportText(identity: Identity) -> String? {
        guard identity == self.identity, hasAccessibleViewport else { return nil }
        let terminal = terminalView.getTerminal()
        let rowCount = min(terminal.rows, Self.maximumAccessibilityLines)
        let firstRow = max(terminal.rows - rowCount, 0)
        var remaining = Self.maximumAccessibilityCharacters
        var lines: [String] = []
        lines.reserveCapacity(rowCount)

        for row in firstRow..<(firstRow + rowCount) where remaining > 0 {
            guard let line = terminal.getLine(row: row) else { break }
            var scalars = String.UnicodeScalarView()
            let cellCount = min(line.getTrimmedLength(), terminal.cols)
            var previousWidth: Int8 = 0
            for column in 0..<cellCount where remaining > 0 {
                let cell = line[column]
                let character = terminal.getCharacter(for: cell)
                if previousWidth == 2, character == "\0" {
                    previousWidth = cell.width
                    continue
                }
                for scalar in character.unicodeScalars {
                    guard remaining > 0 else { break }
                    scalars.append(scalar)
                    remaining -= 1
                }
                previousWidth = cell.width
            }
            lines.append(String(scalars))
            if row + 1 < firstRow + rowCount, remaining > 0 { remaining -= 1 }
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    var admitsFocus: Bool { !isDisposed && isVisible && interactionAdmission() }
    func acquiredFocus() { if admitsFocus { didFocus() } }

    /// Synchronous UI admission for a reviewed close. Actor input holds are a
    /// separate awaited barrier; this never discards queued transport bytes.
    @discardableResult
    public func setInputEnabled(_ enabled: Bool) -> Bool {
        guard !isDisposed, enabled || !hasMarkedText else { return false }
        isInputEnabled = enabled
        return true
    }

    /// Ignore hidden/zero geometry, retaining the last actual cell dimensions.
    /// Initial spike ceiling is 4000×2400 points; production memory limits still
    /// need measurement against cell and scrollback allocations.
    public func layout(width: Double, height: Double) {
        guard !isDisposed, isVisible, width.isFinite, height.isFinite,
              width >= 80, height >= 40, width <= 4_000, height <= 2_400 else { return }
        terminalView.setFrameSize(NSSize(width: width, height: height))
    }

    /// Owner must resolve IME before removing its view, just as for hide.
    @discardableResult
    public func dispose() -> Bool {
        guard !isDisposed else { return true }
        guard !terminalView.hasMarkedText() else { return false }
        isDisposed = true; input = nil; size = nil; pasteRejected = nil
        interactionAdmission = { false }; accessibilityAdmission = { false }; didFocus = {}
        terminalView.owner = nil; terminalView.terminalDelegate = nil
        return true
    }

    var admitsUserInput: Bool { admitsFocus && isInputEnabled }
    func refusePaste(_ message: String) { pasteRejected?(message) }
    public func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard !isDisposed, source === terminalView, feeding || admitsUserInput else { return }
        // Renderer protocol replies remain active while hidden. PTY supervisor
        // must enforce its bounded queue; no accumulating buffer lives here.
        input?(identity, Data(data))
    }
    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard !isDisposed, source === terminalView, isVisible, newCols > 0, newRows > 0,
              newCols != columns || newRows != rows else { return }
        columns = newCols; rows = newRows
        size?(identity, columns, rows)
    }
    public func setTerminalTitle(source: TerminalView, title: String) {
        guard !isDisposed, source === terminalView else { return }
        self.title = String(title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(128))
    }
    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    public func scrolled(source: TerminalView, position: Double) {}
    public func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    public func bell(source: TerminalView) {}
    public func clipboardCopy(source: TerminalView, content: Data) {}
    public func clipboardRead(source: TerminalView) -> Data? { nil }
    public func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

@MainActor
final class InputGatedTerminalView: TerminalView {
    private static let pasteboard = NSPasteboard.withUniqueName()
    weak var owner: RetainedTerminalRenderer?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if owner != nil { applyTerminalAppearance() }
    }

    func applyTerminalAppearance() {
        let appearance = effectiveAppearance
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let palette = TerminalAppearance.ansiForegrounds(dark: dark)
        appearance.performAsCurrentDrawingAppearance {
            // Repaint for the new theme without resetting the program's configured colors.
            let fallback = NSColor.textColor.usingColorSpace(.sRGB) ?? .textColor
            let surface = NSColor.textBackgroundColor
            defaultBackgroundForeground = { foreground, background, index, faint in
                guard background == surface else { return nil }
                let color = index.map { palette[$0] } ?? foreground
                return faint ? TerminalAppearance.faint(color, on: background, fallback: fallback) : color
            }
        }
    }
    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
            switch event.charactersIgnoringModifiers {
            case "c": copy(self); return
            case "v": paste(self); return
            default: break
            }
        }
        guard owner?.admitsUserInput == true else { return }
        // Keep Option text composition while restoring word motion for shells.
        let modifiers = event.modifierFlags.intersection([.option, .command, .control, .shift])
        if modifiers == .option && getTerminal().keyboardEnhancementFlags.isEmpty {
            switch event.keyCode {
            case 123: send(EscapeSequences.emacsBack); return
            case 124: send(EscapeSequences.emacsForward); return
            default: break
            }
        }
        super.keyDown(with: event)
    }
    override func isAccessibilityElement() -> Bool { owner?.hasAccessibleViewport == true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityLabel() -> String? { "Terminal" }
    override func accessibilityValue() -> Any? {
        guard let owner else { return nil }
        return owner.accessibilityViewportText(identity: owner.identity)
    }
    override func becomeFirstResponder() -> Bool {
        guard owner?.admitsFocus == true else { return false }
        let accepted = super.becomeFirstResponder()
        if accepted { owner?.acquiredFocus() }
        return accepted
    }
    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard owner?.admitsUserInput == true else { return }
        super.insertText(string, replacementRange: replacementRange)
    }
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard owner?.admitsUserInput == true else { return }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }
    override func paste(_ sender: Any) {
        performPaste(from: Self.pasteboard)
    }
    func performPaste(from pasteboard: NSPasteboard) {
        guard owner?.admitsUserInput == true else { return }
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return }
        let bracketed = getTerminal().bracketedPasteMode
        guard !text.unicodeScalars.contains(where: { scalar in
            scalar.value == 0x1b || scalar.value == 0x7f ||
                (scalar.value < 0x20 && scalar.value != 0x09 && scalar.value != 0x0a && scalar.value != 0x0d) ||
                (0x80...0x9f).contains(scalar.value)
        }) else {
            owner?.refusePaste("Terminal paste contains control characters and was not sent.")
            return
        }
        guard bracketed || (!text.utf8.contains(0x0a) && !text.utf8.contains(0x0d)) else {
            owner?.refusePaste("Multiline terminal paste requires bracketed paste mode. Nothing was sent.")
            return
        }
        let delimiters = bracketed ? EscapeSequences.bracketedPasteStart.count + EscapeSequences.bracketedPasteEnd.count : 0
        guard text.utf8.count <= 65_536 - delimiters else {
            owner?.refusePaste("Terminal paste exceeds 64 KiB. Nothing was sent.")
            return
        }
        guard bracketed else { super.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)); return }
        unmarkText()
        var bytes = EscapeSequences.bracketedPasteStart
        bytes.reserveCapacity(bytes.count + text.utf8.count + EscapeSequences.bracketedPasteEnd.count)
        bytes.append(contentsOf: text.utf8)
        bytes.append(contentsOf: EscapeSequences.bracketedPasteEnd)
        send(data: bytes[...])
    }
    override func copy(_ sender: Any) { performCopy(to: Self.pasteboard) }
    func performCopy(to pasteboard: NSPasteboard) {
        guard let text = getSelection() else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
