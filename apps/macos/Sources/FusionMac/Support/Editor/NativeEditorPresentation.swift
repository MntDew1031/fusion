import AppKit

/// Owns only derived display state. Text storage and the retained session remain
/// the single editable buffer; colors are temporary layout-manager attributes.
@MainActor
final class NativeEditorPresentation: NSObject, NSTextStorageDelegate {
    weak var textView: NSTextView?
    weak var scrollView: NSScrollView?
    var didUpdateCursor: ((Int, Int, Int, String) -> Void)?
    private(set) var index: NativeEditorLineIndex
    private(set) var language: NativeEditorLanguage = .plain
    private var pending: DispatchWorkItem?
    private var coloredRange = NSRange(location: 0, length: 0)
    private(set) var lastHighlightedUTF16 = 0
    private var ruler: NativeEditorLineRuler?
    private var isStopped = false
    private var isActive = false

    init(textView: NSTextView, scrollView: NSScrollView) {
        self.textView = textView; self.scrollView = scrollView
        index = NativeEditorLineIndex(textView.string as NSString)
        super.init()
        textView.textStorage?.delegate = self
        let ruler = NativeEditorLineRuler(scrollView: scrollView, orientation: .verticalRuler)
        ruler.presentation = self
        ruler.clientView = textView
        self.ruler = ruler
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }

    func configure(language: NativeEditorLanguage) {
        guard !isStopped, self.language != language else { return }
        self.language = language
        schedule()
    }
    func setActive(_ active: Bool) {
        isActive = active
        if active { schedule() } else { pending?.cancel(); pending = nil }
    }
    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard !isStopped, editedMask.contains(.editedCharacters) else { return }
        if coloredRange.length > 0 {
            // AppKit moves temporary runs with character edits. Keep both the
            // old and shifted envelope until the next bounded recolor clears
            // it, including attributes inherited by newly inserted text.
            let oldEditEnd = editedRange.location + editedRange.length - delta
            func shifted(_ position: Int) -> Int {
                if position >= oldEditEnd { return position + delta }
                if position > editedRange.location { return NSMaxRange(editedRange) }
                return position
            }
            let lower = max(0, min(coloredRange.location, shifted(coloredRange.location)))
            let upper = min(textStorage.length, max(NSMaxRange(coloredRange), shifted(NSMaxRange(coloredRange))))
            coloredRange = NSRange(location: min(lower, upper), length: max(0, upper - lower))
        }
        index.update(textStorage.string as NSString, editedRange: editedRange, delta: delta)
        updateCursor()
        schedule()
    }
    func updateCursor() {
        guard !isStopped, let textView else { return }
        let text = textView.string as NSString, offset = min(text.length, max(0, textView.selectedRange().location))
        let line = index.line(at: offset)
        let start = min(offset, index.starts[line])
        let column = text.substring(with: NSRange(location: start, length: offset - start)).unicodeScalars.count + 1
        didUpdateCursor?(line + 1, column, index.starts.count, index.lineEndingName)
        ruler?.needsDisplay = true
    }
    @objc private func viewportChanged() { schedule(); ruler?.needsDisplay = true }
    func schedule() {
        pending?.cancel()
        guard !isStopped, isActive else { return }
        let work = DispatchWorkItem { [weak self] in self?.refreshNow() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80), execute: work)
    }
    func refreshNow() {
        pending?.cancel(); pending = nil
        guard !isStopped, isActive, let textView, !textView.hasMarkedText(), let layout = textView.layoutManager,
              let container = textView.textContainer else { return }
        let text = textView.string as NSString
        let oldRange = NSIntersectionRange(coloredRange, NSRange(location: 0, length: text.length))
        if oldRange.length > 0 { layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: oldRange) }
        coloredRange = NSRange(location: 0, length: 0)
        lastHighlightedUTF16 = 0
        if language != .plain && text.length > 0 {
            let bounds = textView.visibleRect.offsetBy(dx: -textView.textContainerOrigin.x, dy: -textView.textContainerOrigin.y)
            let glyphs = layout.glyphRange(forBoundingRect: bounds, in: container)
            let visible = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let firstLine = index.line(at: min(text.length, visible.location))
            // A complete preceding line supplies modest lexical context. The
            // hard cap bounds pathological single lines and giant documents.
            let start = index.starts[max(0, firstLine - 1)]
            let range = NSRange(location: start, length: min(NativeEditorSyntax.maximumUTF16, text.length - start))
            var safeRange = range
            if NSMaxRange(range) < text.length && range.length > 0 {
                let last = text.character(at: NSMaxRange(range) - 1)
                if (0xD800...0xDBFF).contains(last) { safeRange.length -= 1 }
            }
            let snippet = text.substring(with: safeRange) as NSString
            for token in NativeEditorSyntax.tokens(snippet, language: language) {
                layout.addTemporaryAttribute(.foregroundColor, value: NativeEditorSyntax.color(token.kind),
                    forCharacterRange: NSRange(location: safeRange.location + token.range.location, length: token.range.length))
            }
            coloredRange = safeRange
            lastHighlightedUTF16 = safeRange.length
        }
        ruler?.updateThickness()
        ruler?.needsDisplay = true
    }
    func stop() {
        isStopped = true; pending?.cancel(); pending = nil
        NotificationCenter.default.removeObserver(self)
        textView?.textStorage?.delegate = nil
        if let layout = textView?.layoutManager, let textView {
            let range = NSIntersectionRange(coloredRange, NSRange(location: 0, length: (textView.string as NSString).length))
            if range.length > 0 { layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range) }
        }
        ruler?.presentation = nil; didUpdateCursor = nil
    }
}

@MainActor
final class NativeEditorLineRuler: NSRulerView {
    weak var presentation: NativeEditorPresentation?
    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    override var isFlipped: Bool { true }
    func updateThickness() {
        let digits = max(3, String(presentation?.index.starts.count ?? 1).count)
        let target = CGFloat(digits) * 7 + 18
        if ruleThickness != target { ruleThickness = target }
    }
    override func drawHashMarksAndLabels(in rect: NSRect) {
        (presentation?.textView?.backgroundColor ?? NSColor(Spectrum.canvas)).setFill(); bounds.fill()
        guard let presentation, let textView = presentation.textView, let layout = textView.layoutManager,
              let container = textView.textContainer else { return }
        let visible = textView.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible.offsetBy(dx: -textView.textContainerOrigin.x,
            dy: -textView.textContainerOrigin.y), in: container)
        let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let first = presentation.index.line(at: chars.location)
        let last = min(presentation.index.starts.count - 1, presentation.index.line(at: NSMaxRange(chars)) + 1)
        let active = presentation.index.line(at: textView.selectedRange().location)
        // Drawing work scales with the viewport, never the whole document.
        for line in first...min(last, first + 500) {
            let offset = presentation.index.starts[line]
            let fragment: NSRect
            if offset == (textView.string as NSString).length {
                fragment = layout.extraLineFragmentRect
            } else {
                let glyph = layout.glyphIndexForCharacter(at: offset)
                fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            }
            let point = convert(NSPoint(x: 0, y: fragment.minY + textView.textContainerOrigin.y), from: textView)
            guard point.y >= -20, point.y <= bounds.height + 20 else { continue }
            let label = String(line + 1) as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: numberFont,
                .foregroundColor: line == active ? NSColor.labelColor : NSColor.secondaryLabelColor]
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 9, y: point.y + 1), withAttributes: attrs)
        }
    }
}
