import AppKit
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeEditorCodePresentationTests: XCTestCase {
    func testInstalledTemporarySyntaxColorsMeetTextContrastInBothAppearances() async throws {
        let source = "let value = [\"key\": 42, \"plain\"] // note"
        let session = NativeEditorSession(document: try EditorDocument(baseline: EditorTextCodec.decode(Data(source.utf8))))
        defer { session.dispose() }
        let host = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 600, height: 200)); host.bind(session)
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        session.configureLanguage(fileName: "sample.swift")
        try await Task.sleep(for: .milliseconds(150))
        let revision = session.document.revision, bytes = session.document.bytesForExportedCopy()
        let tokens = NativeEditorSyntax.tokens(source as NSString, language: .swift)
        XCTAssertEqual(Set(tokens.map { String(describing: $0.kind) }).count, 5)
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                MainActor.assumeIsolated {
                    let background = Self.components(view.backgroundColor)
                    for token in tokens {
                        let color = view.layoutManager?.temporaryAttribute(.foregroundColor,
                            atCharacterIndex: token.range.location, effectiveRange: nil) as? NSColor
                        XCTAssertNotNil(color)
                        guard let color else { continue }
                        let fg = Self.components(color)
                        XCTAssertFalse([NSColor(Spectrum.warning), NSColor(Spectrum.danger)].contains {
                            Self.components($0) == fg
                        }, "\(name.rawValue) \(token.kind) should not use feedback colors")
                        let composed = (0..<3).map { fg[$0] * fg[3] + background[$0] * (1 - fg[3]) }
                        let a = Self.luminance(composed), b = Self.luminance(background)
                        XCTAssertGreaterThanOrEqual((max(a, b) + 0.05) / (min(a, b) + 0.05), 4.5,
                            "\(name.rawValue) \(token.kind)")
                    }
                }
            }
        }
        XCTAssertEqual(session.document.revision, revision)
        XCTAssertEqual(session.document.bytesForExportedCopy(), bytes)
        XCTAssertFalse(session.canUndo)
    }

    private static func components(_ color: NSColor) -> [Double] {
        let resolved = color.usingColorSpace(.sRGB)!
        return [Double(resolved.redComponent), Double(resolved.greenComponent), Double(resolved.blueComponent), Double(resolved.alphaComponent)]
    }
    private static func luminance(_ color: [Double]) -> Double {
        let c = color.prefix(3).map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return c[0] * 0.2126 + c[1] * 0.7152 + c[2] * 0.0722
    }

    func testIncrementalLineIndexMatchesFreshIndexAcrossUnicodeCRLFEdits() {
        var content = "alpha\r\n😀two\nthree\rfinal\u{2028}" as NSString
        var index = NativeEditorLineIndex(content)
        XCTAssertEqual(index.starts.count, 5)
        // Exercise newline merging/splitting, EOF, Unicode and many replacement
        // shapes against an independent full rebuild after each actual edit.
        for step in 0..<120 {
            let position = (step * 7) % (content.length + 1)
            let safePosition = position > 0 && position < content.length && (0xDC00...0xDFFF).contains(content.character(at: position)) ? position - 1 : position
            let oldRange = content.length > safePosition && step % 3 == 0
                ? content.rangeOfComposedCharacterSequence(at: safePosition) : NSRange(location: safePosition, length: 0)
            let replacement = ["\r", "\n", "x", "😀", "\r\n", "", "λ\n"][step % 7]
            content = content.replacingCharacters(in: oldRange, with: replacement) as NSString
            index.update(content, editedRange: NSRange(location: oldRange.location, length: (replacement as NSString).length),
                         delta: (replacement as NSString).length - oldRange.length)
            XCTAssertEqual(index.starts, NativeEditorLineIndex(content).starts, "step \(step)")
            XCTAssertEqual(index.lineEndingName, NativeEditorLineIndex(content).lineEndingName, "step \(step)")
        }
    }

    func testLineEndingStatusIsExactBeyondLongFirstLineAndForMixedFiles() {
        XCTAssertEqual(NativeEditorLineIndex((String(repeating: "x", count: 5_000) + "\r\n") as NSString).lineEndingName, "CRLF")
        XCTAssertEqual(NativeEditorLineIndex("a\r\nb\n" as NSString).lineEndingName, "Mixed")
        XCTAssertEqual(NativeEditorLineIndex("one line" as NSString).lineEndingName, "None")
    }

    func testLanguageTokensAndHardBound() {
        let examples: [(String, NativeEditorLanguage, String)] = [
            ("file.swift", .swift, "let title = \"Hi\" // comment"),
            ("file.tsx", .typescript, "const count = 42; // comment"),
            ("file.js", .javascript, "function run() { return true; }"),
            ("file.json", .json, "{\"key\": 42}"),
            ("file.yaml", .yaml, "key: \"value\" # comment"),
            ("file.py", .python, "def run(): # comment\n  return 42"),
            ("file.sh", .shell, "if true; then echo \"hi\"; fi # comment")
        ]
        for (name, language, text) in examples {
            XCTAssertEqual(NativeEditorLanguage.filename(name), language)
            XCTAssertFalse(NativeEditorSyntax.tokens(text as NSString, language: language).isEmpty)
        }
        let giant = String(repeating: "let x = 123; ", count: 100_000) as NSString
        XCTAssertTrue(NativeEditorSyntax.tokens(giant, language: .swift).allSatisfy { NSMaxRange($0.range) <= NativeEditorSyntax.maximumUTF16 })
        XCTAssertTrue(NativeEditorSyntax.tokens("hello" as NSString, language: .plain).isEmpty)
    }

    func testHighlightAndRulerNeverChangeTextRevisionUndoOrSelection() async throws {
        let session = NativeEditorSession(document: try EditorDocument(baseline: EditorTextCodec.decode(Data("let name = \"😀\"\r\n".utf8))))
        defer { session.dispose() }
        let host = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        host.bind(session)
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        session.configureLanguage(fileName: "hello.swift")
        try session.replaceText("let name = \"changed\"\r\n😀a")
        try session.select(range: NSRange(location: ("let name = \"changed\"\r\n😀" as NSString).length, length: 0))
        let bytes = session.document.bytesForExportedCopy(), revision = session.document.revision, selection = session.selectedRange
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(scroll.hasVerticalRuler && scroll.rulersVisible)
        XCTAssertTrue(scroll.verticalRulerView is NativeEditorLineRuler)
        XCTAssertNotNil(view.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil))
        XCTAssertEqual(session.document.bytesForExportedCopy(), bytes)
        XCTAssertEqual(session.document.revision, revision)
        XCTAssertEqual(session.selectedRange, selection)
        XCTAssertEqual(session.cursorLine, 2); XCTAssertEqual(session.cursorColumn, 2)
        XCTAssertEqual(session.languageName, "Swift"); XCTAssertEqual(session.encodingName, "UTF-8")
        XCTAssertEqual(session.lineEndingName, "CRLF"); XCTAssertEqual(session.lineCount, 2)
        XCTAssertTrue(session.undo()); XCTAssertEqual(session.document.text, "let name = \"😀\"\r\n")
        XCTAssertTrue(session.redo()); XCTAssertEqual(session.document.bytesForExportedCopy(), bytes)
    }

    func testTabUsesNativeUndoAndCompositionRemainsUntouchedByHighlight() async throws {
        let session = NativeEditorSession(document: try EditorDocument(baseline: EditorTextCodec.decode(Data("x".utf8))))
        let host = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 500, height: 250)); host.bind(session)
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        let view = try XCTUnwrap(scroll.documentView as? NativeEditorTextView)
        try session.select(range: NSRange(location: 1, length: 0))
        view.insertTab(nil)
        XCTAssertEqual(session.document.text, "x\t")
        XCTAssertTrue(session.undo()); XCTAssertEqual(session.document.text, "x")
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 1, length: 0))
        let marked = view.string, revision = session.document.revision
        session.configureLanguage(fileName: "example.py")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(view.string, marked); XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(session.document.revision, revision)
        view.insertTab(nil); XCTAssertEqual(view.string, marked)
        session.dispose()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(view.textStorage?.delegate)
        XCTAssertFalse(session.canUndo)
    }

    func testHighlightBoundAndNoCrossAttachmentState() async throws {
        let text = String(repeating: "let value = 1\n", count: 8_000)
        let session = NativeEditorSession(document: try EditorDocument(baseline: EditorTextCodec.decode(Data(text.utf8))))
        defer { session.dispose() }
        let first = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 500, height: 200)); first.bind(session)
        let scroll = try XCTUnwrap(first.subviews.first as? NSScrollView)
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        session.configureLanguage(fileName: "large.swift")
        let second = NativeEditorMountView(frame: first.frame); second.bind(session); first.unbind()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(scroll.superview === second)
        XCTAssertNotNil(view.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil))
        XCTAssertNil(view.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 50_000, effectiveRange: nil))
        XCTAssertEqual(session.document.text, text)
        XCTAssertEqual(session.lineCount, 8_001)
        // AppKit can shift existing temporary colors past the prior 32K
        // envelope after insertion. Switching to plain text must clear them.
        view.insertText(String(repeating: "x", count: 200), replacementRange: NSRange(location: 0, length: 0))
        session.configureLanguage(fileName: "large.txt")
        try await Task.sleep(for: .milliseconds(150))
        for offset in stride(from: 0, through: 33_000, by: 5) {
            XCTAssertNil(view.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: offset, effectiveRange: nil))
        }
    }
}
