import AppKit
import FusionCore
import SwiftUI

/// Display-only projection. The hunk plan and the native review retain authority
/// over selected bytes and approval; this text is never passed to a writer.
struct NativeAgentReviewDiff {
    struct Highlight: Equatable {
        let range: NSRange
        let isAddition: Bool
    }

    let text: String
    let added: Int
    let removed: Int
    let firstChangeUTF16: Int
    let highlights: [Highlight]

    init?(original: String, proposed: String) {
        guard let plan = try? NativeAgentMutationHunkPlan(originalText: original, proposedText: proposed) else { return nil }
        self.init(original: original, proposed: proposed, plan: plan)
    }

    init(original: String, proposed: String, plan: NativeAgentMutationHunkPlan) {
        let before = Self.lines(original), after = Self.lines(proposed)
        added = plan.hunks.reduce(0) { $0 + $1.proposedLines.count }
        removed = plan.hunks.reduce(0) { $0 + $1.originalLines.count }
        var output = "Old  New  Change\n"
        var length = output.utf16.count
        var highlights: [Highlight] = []

        func appendText(_ line: String) {
            output += line
            length += line.utf16.count
        }
        var oldCursor = 0, newCursor = 0

        func append(_ old: Int?, _ new: Int?, _ marker: String, _ value: String) {
            let oldNumber = old.map { String($0 + 1) } ?? ""
            let newNumber = new.map { String($0 + 1) } ?? ""
            let line = "\(oldNumber)\t\(newNumber)\t\(marker) \(value)"
            if marker == "+" || marker == "-" {
                highlights.append(Highlight(range: NSRange(location: length, length: line.utf16.count),
                                            isAddition: marker == "+"))
            }
            appendText(line + "\n")
        }
        func context(_ oldRange: Range<Int>, newStart: Int) {
            for old in oldRange where old < before.count {
                append(old, newStart + old - oldRange.lowerBound, " ", before[old])
            }
        }
        for hunk in plan.hunks {
            let gap = hunk.originalLines.lowerBound - oldCursor
            if gap > 0 {
                if oldCursor == 0 && plan.hunks.first?.id == hunk.id {
                    if gap > 3 { appendText("⋯\n") }
                    let start = max(oldCursor, hunk.originalLines.lowerBound - 3)
                    context(start..<hunk.originalLines.lowerBound, newStart: newCursor + start - oldCursor)
                } else if gap > 6 {
                    context(oldCursor..<(oldCursor + 3), newStart: newCursor)
                    appendText("⋯\n")
                    let start = hunk.originalLines.lowerBound - 3
                    context(start..<hunk.originalLines.lowerBound, newStart: newCursor + start - oldCursor)
                } else {
                    context(oldCursor..<hunk.originalLines.lowerBound, newStart: newCursor)
                }
            }
            let oldStart = hunk.originalLines.isEmpty ? hunk.originalLines.lowerBound : hunk.originalLines.lowerBound + 1
            let newStart = hunk.proposedLines.isEmpty ? hunk.proposedLines.lowerBound : hunk.proposedLines.lowerBound + 1
            appendText("@@ -\(oldStart),\(hunk.originalLines.count) +\(newStart),\(hunk.proposedLines.count) @@\n")
            for old in hunk.originalLines where old < before.count { append(old, nil, "-", before[old]) }
            for new in hunk.proposedLines where new < after.count { append(nil, new, "+", after[new]) }
            oldCursor = hunk.originalLines.upperBound
            newCursor = hunk.proposedLines.upperBound
        }
        let remaining = before.count - oldCursor
        if remaining > 0 {
            let end = min(before.count, oldCursor + 3)
            context(oldCursor..<end, newStart: newCursor)
            if remaining > 3 { appendText("⋯\n") }
        }
        if plan.hunks.isEmpty { appendText("No text changes\n") }
        let oldEnding = Self.finalLineBreak(original)
        let newEnding = Self.finalLineBreak(proposed)
        if oldEnding.body.utf8.elementsEqual(newEnding.body.utf8), oldEnding.hasBreak != newEnding.hasBreak {
            appendText(newEnding.hasBreak ? "Only the final line break is added.\n"
                : "Only the final line break is removed.\n")
        }
        text = output
        self.highlights = highlights
        firstChangeUTF16 = highlights.first?.range.location ?? 0
    }

    private static func lines(_ text: String) -> [String] {
        let bytes = Array(text.utf8)
        var lines: [String] = [], start = 0, cursor = 0
        while cursor < bytes.count {
            let byte = bytes[cursor]
            if byte == 10 || byte == 13 {
                let end = cursor
                if byte == 13 && cursor + 1 < bytes.count && bytes[cursor + 1] == 10 { cursor += 1 }
                lines.append(String(decoding: bytes[start..<end], as: UTF8.self))
                start = cursor + 1
            }
            cursor += 1
        }
        if start < bytes.count { lines.append(String(decoding: bytes[start...], as: UTF8.self)) }
        return lines
    }

    private static func finalLineBreak(_ text: String) -> (body: String, hasBreak: Bool) {
        if let last = text.last, last == "\r\n" || last == "\n" || last == "\r" {
            return (String(text.dropLast()), true)
        }
        return (text, false)
    }
}

/// A read-only native text surface for complete file reviews. NSTextView keeps
/// long files selectable and lays out visible text without a giant SwiftUI Text.
struct NativeAgentReviewText: NSViewRepresentable {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let text: String
    let accessibilityTitle: String
    var wrapsLines = false
    var initialScrollLocation: Int? = nil
    var highlights: [NativeAgentReviewDiff.Highlight] = []

    func makeNSView(context: Context) -> NSScrollView {
        Self.makeScrollView(text: text, accessibilityTitle: accessibilityTitle, wrapsLines: wrapsLines,
            initialScrollLocation: initialScrollLocation, fontSize: fontSize, highlights: highlights)
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        Self.update(view, text: text, accessibilityTitle: accessibilityTitle, wrapsLines: wrapsLines,
            initialScrollLocation: initialScrollLocation, fontSize: fontSize, highlights: highlights)
    }

    private var fontSize: CGFloat {
        let scale: CGFloat = dynamicTypeSize.isAccessibilitySize ? 1.5 :
            dynamicTypeSize >= .xxxLarge ? 1.25 : dynamicTypeSize >= .xLarge ? 1.12 : 1
        return NSFont.systemFontSize * scale
    }

    private final class ReviewScrollView: NSScrollView {
        var appliedScrollLocation: Int?
        var highlights: [NativeAgentReviewDiff.Highlight] = []
    }

    static func makeScrollView(text: String, accessibilityTitle: String, wrapsLines: Bool = false,
        initialScrollLocation: Int? = nil, fontSize: CGFloat = NSFont.systemFontSize,
        highlights: [NativeAgentReviewDiff.Highlight] = []) -> NSScrollView {
        let scroll = ReviewScrollView()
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
        update(scroll, text: text, accessibilityTitle: accessibilityTitle, wrapsLines: wrapsLines,
            initialScrollLocation: initialScrollLocation, fontSize: fontSize, highlights: highlights)
        return scroll
    }

    static func update(_ scroll: NSScrollView, text: String, accessibilityTitle: String, wrapsLines: Bool = false,
        initialScrollLocation: Int? = nil, fontSize: CGFloat = NSFont.systemFontSize,
        highlights: [NativeAgentReviewDiff.Highlight] = []) {
        guard let contents = scroll.documentView as? NSTextView else { return }
        contents.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        scroll.hasHorizontalScroller = !wrapsLines
        contents.isHorizontallyResizable = !wrapsLines
        contents.autoresizingMask = wrapsLines ? [.width] : []
        contents.textContainer?.widthTracksTextView = wrapsLines
        if wrapsLines {
            let width = scroll.contentSize.width > 0 ? scroll.contentSize.width : contents.frame.width
            contents.setFrameSize(NSSize(width: width, height: contents.frame.height))
            contents.textContainer?.containerSize = NSSize(width: width,
                height: CGFloat.greatestFiniteMagnitude)
        } else {
            contents.textContainer?.containerSize = contents.maxSize
        }
        let textChanged = !contents.string.utf8.elementsEqual(text.utf8)
        if textChanged {
            contents.string = text
            contents.setSelectedRange(NSRange(location: 0, length: 0))
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            (scroll as? ReviewScrollView)?.appliedScrollLocation = nil
        }
        if let reviewScroll = scroll as? ReviewScrollView, let layout = contents.layoutManager,
           textChanged || reviewScroll.highlights != highlights {
            let fullRange = NSRange(location: 0, length: contents.string.utf16.count)
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
            for highlight in highlights {
                let color: NSColor = highlight.isAddition ? .systemGreen : .systemRed
                layout.addTemporaryAttribute(.backgroundColor, value: color.withAlphaComponent(0.22),
                                             forCharacterRange: highlight.range)
            }
            reviewScroll.highlights = highlights
        }
        if let initialScrollLocation, scroll.contentSize.width > 0,
           let reviewScroll = scroll as? ReviewScrollView,
           reviewScroll.appliedScrollLocation != initialScrollLocation {
            let location = min(max(0, initialScrollLocation), (contents.string as NSString).length)
            contents.layoutManager?.ensureLayout(forCharacterRange: NSRange(location: location, length: 0))
            contents.scrollRangeToVisible(NSRange(location: location, length: 0))
            reviewScroll.appliedScrollLocation = initialScrollLocation
        }
        contents.setAccessibilityLabel(accessibilityTitle)
    }
}
