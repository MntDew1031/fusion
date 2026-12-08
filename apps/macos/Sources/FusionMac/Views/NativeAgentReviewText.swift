import AppKit
import SwiftUI

/// A read-only native text surface for complete file reviews. NSTextView keeps
/// long files selectable and lays out visible text without a giant SwiftUI Text.
struct NativeAgentReviewText: NSViewRepresentable {
    let text: String
    let accessibilityTitle: String
    var wrapsLines = false

    func makeNSView(context: Context) -> NSScrollView {
        Self.makeScrollView(text: text, accessibilityTitle: accessibilityTitle, wrapsLines: wrapsLines)
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        Self.update(view, text: text, accessibilityTitle: accessibilityTitle, wrapsLines: wrapsLines)
    }

    static func makeScrollView(text: String, accessibilityTitle: String, wrapsLines: Bool = false) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let contents = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        contents.isEditable = false
        contents.isSelectable = true
        contents.isRichText = false
        contents.importsGraphics = false
        contents.allowsUndo = false
        contents.isAutomaticLinkDetectionEnabled = false
        contents.isAutomaticDataDetectionEnabled = false
        contents.isAutomaticTextReplacementEnabled = false
        contents.isVerticallyResizable = true
        contents.isHorizontallyResizable = true
        contents.minSize = .zero
        contents.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        contents.textContainer?.containerSize = contents.maxSize
        contents.textContainer?.widthTracksTextView = false
        contents.layoutManager?.allowsNonContiguousLayout = true
        contents.textContainerInset = NSSize(width: 12, height: 12)
        contents.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        contents.textColor = .textColor
        contents.backgroundColor = .textBackgroundColor
        scroll.documentView = contents
        update(scroll, text: text, accessibilityTitle: accessibilityTitle, wrapsLines: wrapsLines)
        return scroll
    }

    static func update(_ scroll: NSScrollView, text: String, accessibilityTitle: String, wrapsLines: Bool = false) {
        guard let contents = scroll.documentView as? NSTextView else { return }
        scroll.hasHorizontalScroller = !wrapsLines
        contents.isHorizontallyResizable = !wrapsLines
        contents.autoresizingMask = wrapsLines ? [.width] : []
        contents.textContainer?.widthTracksTextView = wrapsLines
        if wrapsLines {
            contents.setFrameSize(NSSize(width: scroll.contentSize.width, height: contents.frame.height))
            contents.textContainer?.containerSize = NSSize(width: scroll.contentSize.width,
                height: CGFloat.greatestFiniteMagnitude)
        } else {
            contents.textContainer?.containerSize = contents.maxSize
        }
        if !contents.string.utf8.elementsEqual(text.utf8) {
            contents.string = text
            contents.setSelectedRange(NSRange(location: 0, length: 0))
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        contents.setAccessibilityLabel(accessibilityTitle)
    }
}
