import AppKit
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeEditorReplaceInteractionTests: XCTestCase {
    func testNativeFindBarReplaceAllChangesOnlyOwningDocumentAndSupportsUndoRedo() throws {
        _ = NSApplication.shared
        let original = "café\r\nkeep\rcafé\n"
        let first = NativeEditorSession(document: EditorDocument(baseline:
            try EditorTextCodec.decode(Data(original.utf8))))
        let second = NativeEditorSession(document: EditorDocument(baseline:
            try EditorTextCodec.decode(Data("sibling café\r\n".utf8))))
        let firstHost = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        let secondHost = NativeEditorMountView(frame: NSRect(x: 480, y: 0, width: 320, height: 320))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            firstHost.unbind(); secondHost.unbind()
            first.dispose(); second.dispose()
            window.close()
        }
        try XCTUnwrap(window.contentView).addSubview(firstHost)
        try XCTUnwrap(window.contentView).addSubview(secondHost)
        firstHost.bind(first)
        secondHost.bind(second)
        let firstScroll = try XCTUnwrap(firstHost.subviews.first as? NSScrollView)
        XCTAssertTrue(first.showFind())
        let firstText = try XCTUnwrap(firstScroll.documentView as? NSTextView)
        let replaceItem = NSMenuItem(title: "Replace", action: nil, keyEquivalent: "")
        replaceItem.tag = NSTextFinder.Action.showReplaceInterface.rawValue
        firstText.performTextFinderAction(replaceItem)
        let bar = try XCTUnwrap(firstScroll.findBarView)
        XCTAssertTrue(firstScroll.isFindBarVisible)
        let fields = descendants(bar).compactMap { $0 as? NSTextField }
        let find = try XCTUnwrap(fields.first { $0.placeholderString == "Find" })
        let replacement = try XCTUnwrap(fields.first { $0.placeholderString == "Replace" })
        find.selectText(nil)
        try XCTUnwrap(find.currentEditor()).insertText("café")
        replacement.selectText(nil)
        try XCTUnwrap(replacement.currentEditor()).insertText("tea")
        XCTAssertEqual(find.stringValue, "café")
        XCTAssertEqual(replacement.stringValue, "tea")
        try capture(firstHost, name: "replace-before")
        let replaceAll = NSMenuItem(title: "Replace All", action: nil, keyEquivalent: "")
        replaceAll.tag = NSTextFinder.Action.replaceAll.rawValue
        firstText.performTextFinderAction(replaceAll)
        XCTAssertEqual(first.document.text, "tea\r\nkeep\rtea\n")
        XCTAssertEqual(firstText.string, first.document.text)
        XCTAssertTrue(first.document.isModified)
        XCTAssertEqual(second.document.text, "sibling café\r\n")
        XCTAssertFalse(second.document.isModified)
        try capture(firstHost, name: "replace-after")
        XCTAssertTrue(first.undo())
        XCTAssertEqual(first.document.text, original)
        XCTAssertFalse(first.document.isModified)
        XCTAssertTrue(first.redo())
        XCTAssertEqual(first.document.text, "tea\r\nkeep\rtea\n")
        XCTAssertTrue(first.document.isModified)
        XCTAssertEqual(second.document.text, "sibling café\r\n")
    }

    private func capture(_ view: NSView, name: String) throws {
        guard let root = ProcessInfo.processInfo.environment["FUSION_NATIVE_REPLACE_CAPTURES"] else { return }
        guard DisposableTestRoot.isCapturePath(root, prefix: "fusion-native-replace-") else {
            return XCTFail("Unexpected native replace capture destination")
        }
        let directory = URL(fileURLWithPath: root, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: directory.appendingPathComponent("\(name).png"))
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}
