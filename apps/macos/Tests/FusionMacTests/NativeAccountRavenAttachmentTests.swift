import AppKit
import CryptoKit
import FusionCore
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import FusionMac

@MainActor final class NativeAccountRavenAttachmentTests: XCTestCase {
    typealias Problem = NativeRavenAttachmentProblem
    typealias Tray = NativeRavenAttachmentTray
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("raven-file-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        RavenFileServer.reset { _, _ in (500, [:], Data()) }
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    // MARK: Preparing

    func testPhotoIsScaledTurnedUprightAndLosesItsLocation() throws {
        for type in [UTType.jpeg, .heic] {
            let source = folder.appendingPathComponent("IMG_0001." + type.preferredFilenameExtension!)
            // 20 megapixels, stored sideways, with a location and a camera name.
            let output = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, type.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(output, picture(5_000, 4_000), [
                kCGImagePropertyOrientation: 6,
                kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.5, kCGImagePropertyGPSLatitudeRef: "N",
                                                kCGImagePropertyGPSLongitude: 45.5, kCGImagePropertyGPSLongitudeRef: "E"],
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "SYNTHETIC-CAMERA"],
                kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "SYNTHETIC-COMMENT"],
            ] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(output))
            XCTAssertNotNil(try properties(Data(contentsOf: source))[kCGImagePropertyGPSDictionary])

            let prepared = try NativeRavenAttachmentPreparation.prepare(.file(source))
            let result = try properties(prepared.data)
            XCTAssertTrue(prepared.data.starts(with: [0xFF, 0xD8]))
            XCTAssertTrue(prepared.name.hasSuffix(".jpg") || prepared.name.hasSuffix(".jpeg"), prepared.name)
            let width = try XCTUnwrap(result[kCGImagePropertyPixelWidth] as? Int)
            let height = try XCTUnwrap(result[kCGImagePropertyPixelHeight] as? Int)
            XCTAssertLessThanOrEqual(width * height, 12_000_000)
            XCTAssertGreaterThan(width * height, 11_000_000)
            XCTAssertLessThan(width, height, "Orientation 6 stands the picture up.")
            XCTAssertEqual(result[kCGImagePropertyOrientation] as? Int ?? 1, 1)
            XCTAssertNil(result[kCGImagePropertyGPSDictionary])
            XCTAssertNil(prepared.data.range(of: Data("SYNTHETIC".utf8)))
            XCTAssertNotNil(prepared.thumbnail)
        }
    }

    func testLongThinPicturesAlsoStayWithinTwelveMegapixels() {
        for (width, height) in [(1, 1), (4_000, 3_000), (4_001, 3_001), (60_000, 401), (8_064, 6_048), (3, 40_000_000)] {
            let size = NativeRavenAttachmentPreparation.fitted(width: width, height: height)
            XCTAssertLessThanOrEqual(size.width * size.height, 12_000_000)
            XCTAssertGreaterThanOrEqual(min(size.width, size.height), 1)
        }
    }

    func testFilesAreCheckedByContentAndFoldersAreRefused() throws {
        XCTAssertEqual(try prepare("notes.txt", Data("héllo".utf8)).data, Data("héllo".utf8))
        let pdf = Data("%PDF-1.7 synthetic".utf8)
        XCTAssertEqual(try prepare("report", pdf).name, "report.pdf")
        XCTAssertEqual(try prepare("report", pdf).data, pdf)
        assertProblem("Save this text file as UTF-8 and add it again.") { try self.prepare("old.txt", Data([0x63, 0xE9, 0x20])) }
        assertProblem(Problem.unsupported.message) { try self.prepare("app.zip", Data([0x50, 0x4B, 0, 0])) }
        assertProblem("This file is empty.") { try self.prepare("empty.txt", Data()) }
        assertProblem(Problem.tooLarge.message) { try self.prepare("big.txt", Data(repeating: 0x61, count: 1_048_577)) }
        assertProblem(Problem.tooLarge.message) { try self.prepare("big.pdf", Data("%PDF-".utf8) + Data(repeating: 0x61, count: 10_485_760)) }
        assertProblem(Problem.unreadable.message) { try NativeRavenAttachmentPreparation.prepare(.file(self.folder.appendingPathComponent("missing.txt"))) }
        for name in ["Plain folder", "Tool.app", "Notes.rtfd"] {
            let package = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            assertProblem(Problem.folder.message) { try NativeRavenAttachmentPreparation.prepare(.file(package)) }
            let link = folder.appendingPathComponent(name + " link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: package)
            assertProblem(Problem.folder.message) { try NativeRavenAttachmentPreparation.prepare(.file(link)) }
        }
    }

    func testNamesFollowTheCloudRules() {
        let clean = NativeRavenAttachmentPreparation.cleanName
        XCTAssertEqual(clean("IMG_1.HEIC", "jpg"), "IMG_1.jpg")
        XCTAssertEqual(clean("a/b\\c\u{202E}\u{0007}.txt", nil), "a-b-c--.txt")
        XCTAssertEqual(clean("  ", nil), "File")
        XCTAssertLessThanOrEqual(clean(String(repeating: "👩‍🚀", count: 90) + ".txt", nil).utf16.count, 180)
    }

    func testOnlyLeftoversOfAppsThatEndedAreDeleted() throws {
        let root = folder.appendingPathComponent("copies")
        let mine = try NativeRavenAttachmentFolder(root: root)
        let mode = try FileManager.default.attributesOfItem(atPath: mine.url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)
        // Process 1 always runs. No process has the second number.
        for name in ["1-running", "99999999-ended", "unrelated"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        NativeRavenAttachmentFolder.removeLeftovers(root: root)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
                       [mine.url.lastPathComponent, "1-running", "unrelated"])
        NativeRavenAttachmentFolder.removeOwn(root: root)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["1-running", "unrelated"])
        weak var released: NativeRavenAttachmentFolder?
        let path: String
        do { let copy = try NativeRavenAttachmentFolder(root: root); released = copy; path = copy.url.path }
        XCTAssertNil(released)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    // MARK: Tray

    func testTrayUploadsOneAtATimeAndKeepsTheSameKeyOnRetry() async throws {
        let tray = Tray()
        var keys: [String] = [], sent: [Data] = [], running = 0, most = 0, failNext = true
        tray.upload = { id, name, data, _ in
            keys.append(id); sent.append(data); running += 1; most = max(most, running)
            defer { running -= 1 }
            try await Task.sleep(for: .milliseconds(10))
            if failNext { failNext = false; throw URLError(.networkConnectionLost) }
            return .init(id: UUID().uuidString, name: name, type: "text/plain", size: 5)
        }
        tray.add((1...5).map { text("file \($0).txt") })
        XCTAssertEqual(tray.items.count, 4)
        XCTAssertEqual(tray.notice, Problem.limits)
        try await wait("three files") { tray.ready.count == 3 }
        XCTAssertEqual(most, 1)
        XCTAssertFalse(tray.isReady)
        XCTAssertEqual(tray.take(), [])
        XCTAssertEqual(tray.items[0].problem?.canRetry, true)
        tray.retry(tray.items[0].id)
        try await wait("retry") { tray.isReady }
        XCTAssertEqual(keys.first, keys.last)
        XCTAssertEqual(sent.first, sent.last)
        XCTAssertEqual(Set(keys).count, 4)
        XCTAssertEqual(tray.take().map(\.name), ["file 1.txt", "file 2.txt", "file 3.txt", "file 4.txt"])
        XCTAssertTrue(tray.isEmpty)
    }

    func testTwentyMegabytesIsTheMostForOneMessage() async throws {
        let tray = Tray()
        tray.upload = { _, name, data, _ in .init(id: UUID().uuidString, name: name, type: "application/pdf", size: data.count) }
        let urls = try (1...3).map { index in
            let url = folder.appendingPathComponent("part \(index).pdf")
            try (Data("%PDF-".utf8) + Data(repeating: 0x61, count: 9_000_000)).write(to: url)
            return url
        }
        tray.add(NativeRavenFileReader.files(urls))
        try await wait("limit") { tray.notice != nil && tray.isReady }
        XCTAssertEqual(tray.items.count, 2)
        XCTAssertEqual(tray.notice, Problem.limits)
    }

    func testRemovingAFileCancelsItAndFreesAFinishedOne() async throws {
        let tray = Tray()
        var cancelled = false, freed: [String] = []
        let id = UUID().uuidString
        tray.discard = { freed.append($0.id) }
        tray.upload = { _, name, _, _ in
            if name == "ready.txt" { return .init(id: id, name: name, type: "text/plain", size: 5) }
            do { try await Task.sleep(for: .seconds(30)) } catch { cancelled = true; throw error }
            throw CancellationError()
        }
        tray.add([text("ready.txt"), text("slow.txt")])
        try await wait("second upload") { if case .uploading = tray.items.last?.state { tray.items[0].attachment != nil } else { false } }
        tray.remove(tray.items[1].id)
        try await wait("cancelled") { cancelled }
        tray.remove(tray.items[0].id)
        XCTAssertEqual(freed, [id])
        XCTAssertTrue(tray.isEmpty)
    }

    func testPicturesAreRefusedWhenTheModelCannotReadThem() async throws {
        let tray = Tray()
        var uploads = 0
        tray.upload = { _, name, _, _ in uploads += 1; return .init(id: UUID().uuidString, name: name, type: "text/plain", size: 5) }
        let image = try png(40, 30)
        tray.add([.init(name: "Picture", isPicture: true) { .picture(image, name: "Picture") }, text("notes.txt")])
        try await wait("settled") { tray.items.last?.attachment != nil && tray.items.first?.problem != nil }
        XCTAssertEqual(tray.items[0].problem, .init(message: Problem.vision))
        XCTAssertEqual(uploads, 1)
    }

    // MARK: Drag, drop and paste

    func testDropAndPasteReadFilesAndPicturesButLeaveTextAlone() throws {
        let board = NSPasteboard.forOneTest()
        defer { board.releaseGlobally() }
        let file = folder.appendingPathComponent("a.txt")
        try Data("a".utf8).write(to: file)
        board.clearContents(); board.writeObjects([file as NSURL, folder as NSURL])
        XCTAssertEqual(NativeRavenFileReader.dropped(board).map(\.name), ["a.txt", folder.lastPathComponent])
        XCTAssertEqual(NativeRavenFileReader.pasted(board).count, 2)

        board.clearContents(); board.setData(try png(4, 4), forType: .png)
        XCTAssertEqual(NativeRavenFileReader.pasted(board).map(\.name), ["Pasted picture"])
        board.setString("https://img.test/a.png", forType: .string)
        XCTAssertTrue(NativeRavenFileReader.hasPaste(board), "A browser adds the picture's address.")
        board.clearContents(); board.setData(try png(4, 4), forType: .png); board.setString("Two words", forType: .string)
        XCTAssertFalse(NativeRavenFileReader.hasPaste(board), "Copied text stays text.")
        board.clearContents(); board.setString("Words", forType: .string)
        XCTAssertTrue(NativeRavenFileReader.dropped(board).isEmpty)
        XCTAssertFalse(NativeRavenFileReader.hasPaste(board))
    }

    /// A file dropped on the words of the message box must not type its path there.
    func testMessageBoxCoverTakesFileDragsAndLetsClicksThrough() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: .init(x: 0, y: 0, width: 300, height: 100))
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = content.bounds
        let cover = NativeRavenDropTarget.TargetView(frame: content.bounds)
        content.addSubview(scroll); content.addSubview(cover)
        window.contentView = content
        XCTAssertTrue(cover.registeredDraggedTypes.isEmpty)
        cover.setEnabled(true)
        XCTAssertTrue(cover.registeredDraggedTypes.contains(.fileURL))
        XCTAssertFalse(cover.registeredDraggedTypes.contains(.string))
        let hit = content.hitTest(.init(x: 50, y: 50))
        XCTAssertTrue(hit === scroll.documentView || hit?.isDescendant(of: scroll) == true, "Clicks reach the editor.")
        // AppKit's own choice of drag destination, which cannot be started without the real screen.
        let choose = NSSelectorFromString("_hitTest:dragTypes:")
        if content.responds(to: choose) {
            typealias Function = @convention(c) (NSView, Selector, UnsafePointer<NSPoint>, NSSet) -> NSView?
            let function = unsafeBitCast(content.method(for: choose), to: Function.self)
            var point = NSPoint(x: 50, y: 50)
            XCTAssertTrue(function(content, choose, &point, NSSet(array: [NSPasteboard.PasteboardType.fileURL.rawValue])) === cover)
        }
        cover.setEnabled(false)
        XCTAssertTrue(cover.registeredDraggedTypes.isEmpty)
    }

    func testADropHandsOverFilesOnlyWhileTheyAreAccepted() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.forOneTest()
        defer { board.releaseGlobally() }
        let file = folder.appendingPathComponent("dropped.txt")
        try Data("a".utf8).write(to: file)
        board.clearContents(); board.writeObjects([file as NSURL, folder as NSURL])
        let target = NativeRavenDropTarget.TargetView(frame: .init(x: 0, y: 0, width: 300, height: 100)), drag = SyntheticDrag(board)
        var highlights: [Bool] = [], names: [String] = []
        target.onTarget = { highlights.append($0) }
        target.drop = { names += $0.map(\.name) }
        XCTAssertEqual(target.draggingEntered(drag), [])
        XCTAssertFalse(target.performDragOperation(drag))
        XCTAssertEqual(names, [])
        target.accepts = true
        XCTAssertEqual(target.draggingEntered(drag), .copy)
        XCTAssertEqual(target.draggingUpdated(drag), .copy)
        XCTAssertTrue(target.performDragOperation(drag))
        XCTAssertEqual(names, ["dropped.txt", folder.lastPathComponent])
        XCTAssertEqual(highlights, [true, false, true, false])
        board.clearContents(); board.setString("Words", forType: .string)
        XCTAssertFalse(target.performDragOperation(drag))
    }

    func testPasteWorksFromTheKeyboardAndTheRightClickMenu() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.forOneTest()
        defer { board.releaseGlobally() }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: .init(x: 0, y: 0, width: 300, height: 100))
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = content.bounds
        let marker = NativeRavenPasteMonitor.MarkerView(frame: content.bounds)
        content.addSubview(marker); content.addSubview(scroll)
        window.contentView = content
        let editor = try XCTUnwrap(scroll.documentView as? NSTextView)
        window.makeFirstResponder(editor)
        marker.pasteboard = board
        marker.isEnabled = true
        var pasted: [String] = []
        marker.paste = { pasted += $0.map(\.name) }
        let command = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "v", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9))
        board.clearContents(); board.setString("Words", forType: .string)
        XCTAssertNotNil(marker.handle(command), "Text goes to the editor.")
        board.clearContents(); board.setData(try png(4, 4), forType: .png)
        XCTAssertNil(marker.handle(command))
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .init(x: 20, y: 80), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(marker.menu(for: editor, event: click))
        let paste = try XCTUnwrap(menu.items.first { $0.target === marker })
        XCTAssertTrue(marker.validateMenuItem(paste))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(paste.action), to: paste.target, from: paste))
        XCTAssertEqual(pasted, ["Pasted picture", "Pasted picture"])
        XCTAssertFalse(editor.menu(for: click)?.items.contains { $0.target === marker } == true, "The editor's own menu is unchanged.")
        marker.isEnabled = false
        XCTAssertNotNil(marker.handle(command))
    }

    /// SwiftUI refills the Edit menu as it opens, and macOS runs the chosen item after the menu closes.
    func testEditMenuPasteTakesAPictureOnlyForTheFocusedMessageBox() async throws {
        final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }
        _ = NSApplication.shared
        let board = NSPasteboard.forOneTest(), previousMenu = NSApp.mainMenu
        let window = KeyWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { board.releaseGlobally(); NSApp.mainMenu = previousMenu; window.close() }
        let content = NSView(frame: .init(x: 0, y: 0, width: 300, height: 200))
        let raven = NSTextView.scrollableTextView(), other = NSTextView.scrollableTextView()
        raven.frame = .init(x: 0, y: 0, width: 300, height: 100)
        other.frame = .init(x: 0, y: 100, width: 300, height: 100)
        let marker = NativeRavenPasteMonitor.MarkerView(frame: raven.frame)
        [marker, raven, other].forEach(content.addSubview)
        window.contentView = content
        marker.pasteboard = board
        marker.isEnabled = true
        var pasted: [String] = []
        marker.paste = { pasted += $0.map(\.name) }

        let bar = NSMenu(), edit = NSMenu(title: "Edit"), holder = NSMenuItem()
        holder.submenu = edit
        bar.addItem(holder)
        NSApp.mainMenu = bar
        func fill() -> NSMenuItem {
            edit.removeAllItems()
            return edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        }
        func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: bar) }
        func isBorrowed(_ item: NSMenuItem) -> Bool { item.target === marker }
        _ = fill()
        window.makeFirstResponder(raven.documentView)
        board.clearContents(); board.setData(try png(4, 4), forType: .png)
        post(NSMenu.didBeginTrackingNotification)
        let item = fill()
        XCTAssertTrue(isBorrowed(item), "Taken again after the refill.")
        post(NSMenu.didEndTrackingNotification)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertEqual(pasted, ["Pasted picture"])
        // The key for Paste in another box, before the item has been given back.
        window.makeFirstResponder(other.documentView)
        marker.pasteFiles(item)
        XCTAssertEqual(pasted, ["Pasted picture"])
        XCTAssertFalse(isBorrowed(item))

        post(NSMenu.didBeginTrackingNotification)
        XCTAssertFalse(isBorrowed(fill()), "Another text box keeps its own Paste.")
        post(NSMenu.didEndTrackingNotification)
        window.makeFirstResponder(raven.documentView)
        board.clearContents(); board.setString("Words", forType: .string)
        post(NSMenu.didBeginTrackingNotification)
        XCTAssertFalse(isBorrowed(fill()), "Copied text goes to the editor.")
        post(NSMenu.didEndTrackingNotification)

        board.clearContents(); board.setData(try png(4, 4), forType: .png)
        post(NSMenu.didBeginTrackingNotification)
        let unused = fill()
        XCTAssertTrue(isBorrowed(unused))
        post(NSMenu.didEndTrackingNotification)
        try await wait("given back") { !isBorrowed(unused) && unused.action == #selector(NSText.paste(_:)) }
        XCTAssertFalse(isBorrowed(fill()), "Nothing is taken while the menu is closed.")
    }

    // MARK: Wire

    func testUploadSendsExactMetadataAndBytes() async throws {
        let id = UUID().uuidString.lowercased()
        RavenFileServer.reset { _, _ in (200, ["Content-Type": "application/json"],
            Data(#"{"attachment":{"id":"\#(id)","name":"né.txt","type":"text/plain","size":5}}"#.utf8)) }
        let description = NativeAccountRavenUpload(agentId: "agent", modelId: "model", chatId: "chat", threadGeneration: "g",
                                                   uploadId: id, name: "né, \"a\".txt")
        let saved = try await client().upload(description, data: Data("hello".utf8)) { _ in }
        XCTAssertEqual(saved.id, id)
        let (request, body) = try XCTUnwrap(RavenFileServer.requests.last)
        XCTAssertEqual(request.url?.absoluteString, "https://files.example.test/api/native/v1/account-raven/attachments")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(body, Data("hello".utf8))
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Fusion-Raven-Attachments"), "account-raven-attachments-v1")
        let header = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Fusion-Raven-Upload"))
        XCTAssertTrue(header.allSatisfy(\.isASCII))
        let sent = try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(header.removingPercentEncoding).utf8)) as? [String: String]
        XCTAssertEqual(sent, ["agentId": "agent", "modelId": "model", "chatId": "chat", "threadGeneration": "g",
                              "uploadId": id, "name": "né, \"a\".txt"])
    }

    func testOnlyFileTransfersGetTheLongerLimit() async throws {
        XCTAssertEqual(NativeRavenFileTransfer.idleTimeout, 90)
        XCTAssertEqual(NativeRavenFileTransfer.totalTimeout, 180)
        RavenFileServer.reset { _, _ in (404, ["Content-Type": "application/json"], Data(#"{"error":{"code":"attachment_unavailable"}}"#.utf8)) }
        _ = try? await client().download(.init(id: UUID().uuidString, name: "a.txt", type: "text/plain", size: 5))
        XCTAssertEqual(RavenFileServer.requests.last?.request.timeoutInterval, 90)
        let ordinary = CookieFreeNativeHTTPTransport.makeConfiguration(from: .ephemeral)
        XCTAssertEqual(ordinary.timeoutIntervalForRequest, 25)
        XCTAssertEqual(ordinary.timeoutIntervalForResource, 30)
    }

    func testDownloadNeedsAMatchingDigestAndType() async throws {
        let data = Data("hello".utf8), digest = SHA256.hash(data: Data("hello".utf8)).map { String(format: "%02x", $0) }.joined()
        let file = NativeAccountRavenAttachment(id: UUID().uuidString, name: "a.txt", type: "text/plain", size: 5)
        for (type, value, works) in [("text/plain; charset=utf-8", digest, true), ("text/plain", String(repeating: "0", count: 64), false),
                                     ("text/html", digest, false), ("text/plain", nil, false)] as [(String, String?, Bool)] {
            let headers = ["Content-Type": type, "X-Fusion-Raven-Attachment-SHA256": value].compactMapValues { $0 }
            RavenFileServer.reset { _, _ in (200, headers, data) }
            let result = try? await client().download(file)
            XCTAssertEqual(result, works ? data : nil, type)
        }
        RavenFileServer.reset { _, _ in (200, ["Content-Type": "text/plain"], Data(repeating: 0x61, count: 10_485_761)) }
        do { _ = try await client().download(file); XCTFail("Too large") } catch { XCTAssertEqual(error as? NativeAccountRavenError, .invalidResponse) }
    }

    func testEveryCloudRefusalHasItsOwnAdvice() async throws {
        let retryable: Set<String> = ["upload_size_mismatch", "upload_in_progress", "attachment_processor_unavailable", "attachments_unavailable",
                                      "model_unavailable", "route_changed"]
        for (code, status) in [("file_size_limit", 413), ("image_size_limit", 413), ("attachment_quota", 429), ("pdf_no_readable_text", 422),
                               ("unsupported_format", 422), ("invalid_utf8", 422), ("upload_key_conflict", 409), ("upload_in_progress", 409),
                               ("upload_size_mismatch", 400), ("stale_generation", 409), ("attachment_processor_unavailable", 503),
                               ("invalid_or_unavailable_processor", 422), ("processing_limit", 422), ("pdf_page_or_encryption_limit", 422),
                               ("vision_required", 409), ("attachments_unavailable", 409), ("thread_changed", 409), ("route_changed", 409),
                               ("model_unavailable", 409)] {
            RavenFileServer.reset { _, _ in (status, ["Content-Type": "application/json"], Data(#"{"error":{"code":"\#(code)"}}"#.utf8)) }
            do {
                _ = try await client().upload(.init(agentId: "a", modelId: "m", chatId: "c", threadGeneration: "g", uploadId: "u", name: "a.txt"),
                                              data: Data("a".utf8)) { _ in }
                XCTFail(code)
            } catch {
                let problem = Problem.upload(error)
                XCTAssertEqual(problem.canRetry, retryable.contains(code), code)
                XCTAssertNotEqual(problem.message, "Upload failed. Try again.", code)
            }
        }
        XCTAssertTrue(Problem.upload(NativeAccountRavenError.server(status: 400, code: "upload_size_mismatch")).message.contains("20 seconds"))
    }

    func testSignedOutAccountClosesATransferAtOnce() async throws {
        RavenFileServer.reset { _, _ in nil }
        let lease = NativeMemoryVault.Lease()
        let client = try client(lease: lease)
        let transfer = Task { try await client.download(.init(id: UUID().uuidString, name: "a.txt", type: "text/plain", size: 5)) }
        try await wait("request") { !RavenFileServer.requests.isEmpty }
        lease.revoke()
        let started = Date()
        do { _ = try await transfer.value; XCTFail("Expected an end") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    // MARK: Controller

    func testFilesGoWithTheirMessageAndAFileCanGoAlone() async throws {
        let raven = FilesRaven(), controller = try await ready(raven)
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        XCTAssertTrue(controller.offersAttachments)
        XCTAssertFalse(controller.canSendDraft)
        controller.addFiles([text("notes.txt")])
        XCTAssertFalse(controller.canSendDraft, "An unfinished file holds the message.")
        try await wait("upload") { controller.canSendDraft }
        controller.sendDraft()
        try await wait("start") { await raven.starts.count == 1 }
        let start = await raven.starts[0], uploads = await raven.uploads
        XCTAssertEqual(start.text, "")
        XCTAssertEqual(start.attachmentIDs.count, 1)
        XCTAssertEqual(uploads.first?.chatId, start.chatID.uuidString.lowercased())
        XCTAssertEqual(uploads.first?.threadGeneration, "g")
        XCTAssertTrue(controller.tray.isEmpty)
        await raven.emit(start.runID, 1, .started)
        try await wait("message") { controller.messages.contains { $0.id == "user:" + start.runID.uuidString } }
        XCTAssertEqual(controller.attachments(for: "user:" + start.runID.uuidString).map(\.id), start.attachmentIDs)
    }

    func testARefusedMessageGivesItsFilesBack() async throws {
        let raven = FilesRaven(), controller = try await ready(raven)
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        await raven.failStart(NativeAccountRavenError.startRefused(status: 409, code: "attachment_history_changed"))
        controller.addFiles([text("notes.txt")])
        try await wait("upload") { controller.tray.isReady && controller.canSend }
        controller.draft = "Read this."
        controller.sendDraft()
        try await wait("refused") { controller.chatError != nil }
        XCTAssertEqual(controller.draft, "Read this.")
        XCTAssertEqual(controller.tray.items.map(\.name), ["notes.txt"])
        XCTAssertTrue(controller.tray.isReady)
        XCTAssertEqual(controller.chatError, "The earlier files changed. Review your message and send again.")
        // A file Cloud no longer has must be added again.
        await raven.failStart(NativeAccountRavenError.startRefused(status: 404, code: "attachment_unavailable"))
        try await wait("ready again") { controller.canSendDraft }
        controller.sendDraft()
        try await wait("unavailable") { controller.tray.items.first?.problem == .noLongerAvailable }
        XCTAssertFalse(controller.canSendDraft)
    }

    func testOlderCloudOrNodeHidesTheButtonAndVisionIsPerModel() async throws {
        let old = FilesRaven(accepts: false), oldController = try await ready(old)
        defer { oldController.bind(scope: nil, grantID: nil, client: nil) }
        XCTAssertFalse(oldController.offersAttachments)
        oldController.addFiles([text("notes.txt")])
        XCTAssertTrue(oldController.tray.items.isEmpty)

        let raven = FilesRaven(vision: false), controller = try await ready(raven)
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        XCTAssertTrue(controller.offersAttachments)
        let image = try png(20, 20)
        controller.addFiles([text("notes.txt"), .init(name: "Picture", isPicture: true) { .picture(image, name: "Picture") }])
        try await wait("settled") { controller.tray.items.first?.attachment != nil && controller.tray.items.last?.problem != nil }
        XCTAssertEqual(controller.tray.items.last?.problem?.message, Problem.vision)
        controller.tray.remove(try XCTUnwrap(controller.tray.items.last?.id))
        XCTAssertTrue(controller.canSendDraft, "Text still works.")
    }

    func testEarlierFilesAreOffUntilChosenAndFollowTheSharingChoices() async throws {
        let raven = FilesRaven(locality: .remote), controller = try await ready(raven, history: true)
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.selectModel("model")
        try await wait("remote route") { controller.canSend && controller.earlierFiles.count == 3 }
        XCTAssertTrue(controller.showsCloudNotice, "The full third-party notice shows for a new destination.")
        XCTAssertEqual(controller.earlierFiles.map(\.source), [.local, .otherProvider, .sameDestination])
        XCTAssertEqual(controller.privacyChoices.earlierFiles, [])
        let files = controller.earlierFiles
        XCTAssertNotNil(controller.obstacle(files[0]))
        XCTAssertNotNil(controller.obstacle(files[1]))
        controller.chooseEarlierFile(files[0], include: true)
        XCTAssertEqual(controller.privacyChoices.earlierFiles, [], "Its message is not shared yet.")
        controller.choosePrivacy(\.priorLocal, include: true)
        controller.chooseEarlierFile(files[0], include: true)
        controller.chooseEarlierFile(files[2], include: true)
        XCTAssertEqual(controller.privacyChoices.earlierFiles, [files[0].id, files[2].id])
        controller.choosePrivacy(\.priorLocal, include: false)
        XCTAssertEqual(controller.privacyChoices.earlierFiles, [files[2].id])
        controller.draft = "Compare them."
        XCTAssertEqual(controller.privacyChoices.earlierFiles, [], "A changed message is reviewed again.")
        controller.chooseEarlierFile(files[2], include: true)
        controller.sendDraft()
        try await wait("start") { await raven.starts.count == 1 }
        let start = await raven.starts[0]
        XCTAssertEqual(start.privacyReview?.choices.earlierFiles, [files[2].id])
        XCTAssertEqual(start.attachmentIDs, [])
        await raven.omit(.init(count: 1, ids: [files[1].id]))
        await raven.emit(start.runID, 1, .started)
        await raven.emit(start.runID, 2, .reply("Done"))
        let reply = "reply:" + start.runID.uuidString
        try await wait("named") { controller.omittedNotice(for: reply) != nil }
        XCTAssertEqual(controller.omittedNotice(for: reply), "Earlier files not included in this reply: other.txt")
        XCTAssertNil(controller.omittedNotice(for: "reply:other"))
    }

    func testClearingSigningOutSwitchingAndQuittingStopUploads() async throws {
        enum End: CaseIterable { case clear, signOut, otherAccount, quit }
        for end in End.allCases {
            let raven = FilesRaven(holdUploads: true), controller = try await ready(raven)
            controller.addFiles([text("slow.txt")])
            try await wait("uploading") { await raven.uploads.count == 1 }
            switch end {
            case .clear: controller.clearConversation(generation: "g")
            case .signOut: controller.bind(scope: nil, grantID: nil, client: nil)
            case .otherAccount: controller.bind(scope: try scope("other"), grantID: UUID(), client: FilesRaven())
            case .quit: NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
            }
            try await wait("\(end) cancels") { await raven.cancelledUploads == 1 }
            try await wait("\(end) empties") { controller.tray.isEmpty }
            controller.bind(scope: nil, grantID: nil, client: nil)
        }
    }

    func testSwitchingAppsKeepsAnUploadAndARenewedSignInSendsItAgain() async throws {
        let first = FilesRaven(holdUploads: true), controller = try await ready(first), scope = lastScope!
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.addFiles([text("slow.txt")])
        try await wait("uploading") { await first.uploads.count == 1 }
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        NotificationCenter.default.post(name: NSApplication.didHideNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(50))
        let cancelled = await first.cancelledUploads
        XCTAssertEqual(cancelled, 0)
        XCTAssertEqual(controller.tray.items.count, 1)
        let second = FilesRaven(chat: first.chat)
        controller.bind(scope: scope, grantID: UUID(), client: second)
        await first.closeUploads()
        try await wait("sent on the new sign-in") { controller.tray.isReady }
        let keys = await [first.uploads[0].uploadId, second.uploads[0].uploadId]
        XCTAssertEqual(Set(keys).count, 1)
    }

    func testAConversationReplacedElsewhereKeepsTheRowButNotTheFile() async throws {
        let raven = FilesRaven(), controller = try await ready(raven)
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.addFiles([text("notes.txt")])
        try await wait("upload") { controller.tray.isReady }
        await raven.replaceConversation()
        controller.refreshThread()
        try await wait("changed") { controller.tray.items.first?.problem == .conversationChanged }
    }

    func testHidingRavenDiscardsQueuedThumbnailRequests() async throws {
        let raven = FilesRaven(), controller = try await ready(raven)
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        await raven.holdDownloads(true)
        let first = NativeAccountRavenAttachment(id: UUID().uuidString, name: "first.png", type: "image/png", size: 5)
        let second = NativeAccountRavenAttachment(id: UUID().uuidString, name: "second.png", type: "image/png", size: 5)
        controller.loadPreview(first)
        controller.loadPreview(second)
        for _ in 0..<100 {
            if await raven.downloads == [first.id] { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let before = await raven.downloads
        XCTAssertEqual(before, [first.id])
        controller.setRavenVisibilityEnabled(false)
        await raven.holdDownloads(false)
        controller.loadPreview(second)
        try await Task.sleep(for: .milliseconds(30))
        let hidden = await raven.downloads
        XCTAssertEqual(hidden, [first.id])
        controller.setRavenVisibilityEnabled(true)
        controller.loadPreview(second)
        for _ in 0..<100 {
            if await raven.downloads == [first.id, second.id] { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let restored = await raven.downloads
        XCTAssertEqual(restored, [first.id, second.id])
    }

    func testSavedFilesOpenInsideFusionOnlyAfterTheyMatch() async throws {
        let raven = FilesRaven(), controller = try await ready(raven)
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        let file = NativeAccountRavenAttachment(id: UUID().uuidString, name: "page.html", type: "text/plain", size: 5)
        controller.openFile(file)
        try await wait("open") { controller.openedFile != nil }
        guard case .text("<b>hi</b>")? = controller.openedFile?.content else { return XCTFail("Shown as text") }
        controller.closeOpenedFile()
        await raven.breakDownloads()
        controller.openFile(file)
        try await wait("refused") { controller.chatError != nil }
        XCTAssertNil(controller.openedFile)
        XCTAssertEqual(controller.chatError, "Couldn't open page.html. Try again.")
        controller.openFile(.init(id: UUID().uuidString, name: "gone", type: "text/plain", size: 0, unavailable: true))
        XCTAssertNil(controller.openingFileID)
    }

    func testASavedPDFOpensInFusionAndItsLinksDoNothing() async throws {
        _ = NSApplication.shared
        let page = PDFPage(), document = PDFDocument()
        let link = PDFAnnotation(bounds: .init(x: 20, y: 20, width: 200, height: 40), forType: .link, withProperties: nil)
        link.url = URL(string: "https://evil.test/")
        page.addAnnotation(link)
        document.insert(page, at: 0)
        let data = try XCTUnwrap(document.dataRepresentation())
        let file = NativeAccountRavenAttachment(id: UUID().uuidString, name: "plan.pdf", type: "application/pdf", size: data.count)
        let opened = try XCTUnwrap(NativeAccountRavenOpenedFile.read(file, data: data))
        guard case .pdf = opened.content else { return XCTFail("Expected a PDF") }
        XCTAssertNil(NativeAccountRavenOpenedFile.read(file, data: Data("not a pdf".utf8)))
        let host = NSHostingView(rootView: NativeRavenFileViewer(file: opened) {})
        host.frame = .init(x: 0, y: 0, width: 760, height: 600)
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> PDFView? { (view as? PDFView) ?? view.subviews.lazy.compactMap(find).first }
        let pdf = try XCTUnwrap(find(host))
        XCTAssertEqual(pdf.document?.pageCount, 1)
        // PDFKit opens a link itself unless its delegate takes the click.
        let delegate = try XCTUnwrap(pdf.delegate as? NSObject)
        XCTAssertTrue(delegate.responds(to: #selector(PDFViewDelegate.pdfViewWillClick(onLink:with:))))
        XCTAssertTrue(delegate.responds(to: #selector(PDFViewDelegate.pdfViewOpenPDF(_:forRemoteGoToAction:))))
    }

    // MARK: Helpers

    private var lastScope: NativeCredentialKey?

    private func scope(_ owner: String = "fixture-owner") throws -> NativeCredentialKey {
        .init(account: .init(issuer: try NativeIssuer("https://cloud.example.test"), ownerId: owner), sessionId: UUID())
    }

    private func ready(_ raven: FilesRaven, history: Bool = false) async throws -> NativeAccountRavenController {
        let controller = NativeAccountRavenController(ravenVisibilityEnabled: true, sleep: { duration in
            try await Task.sleep(for: duration >= .seconds(12) ? .milliseconds(70) : .milliseconds(5))
        })
        if history { await raven.addHistory() }
        let scope = try scope()
        lastScope = scope
        controller.bind(scope: scope, grantID: UUID(), client: raven)
        try await wait("Raven is ready") { controller.canSend || (history && !controller.messages.isEmpty && controller.isPeerOnline) }
        return controller
    }

    private func client(lease: NativeMemoryVault.Lease = .init()) throws -> NativeAccountRavenClient {
        let session = try NativeSession(issuer: NativeIssuer("https://files.example.test"), sessionId: UUID(),
            account: NativeAccount(ownerId: "fixture", displayName: "Fixture", email: "fixture@example.test"),
            expiresAt: .distantFuture, capabilities: NativeCapability.allCases)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RavenFileServer.self]
        return NativeAccountRavenClient(grant: .init(session: session, accessToken: try NativeAccessToken("fna1_" + String(repeating: "F", count: 43))),
            transport: CookieFreeNativeHTTPTransport(), streamConfiguration: configuration,
            publication: .init(lease: lease, deadline: .distantFuture, now: { Date() }), supportsPrivacy: true)
    }

    private func text(_ name: String) -> Tray.Choice {
        let url = folder.appendingPathComponent(name)
        try? Data("hello".utf8).write(to: url)
        return .init(name: name, isPicture: false) { .file(url) }
    }

    private func prepare(_ name: String, _ data: Data) throws -> NativeRavenAttachmentPreparation.Prepared {
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return try NativeRavenAttachmentPreparation.prepare(.file(url))
    }

    private func assertProblem(_ message: String, line: UInt = #line, _ work: () throws -> NativeRavenAttachmentPreparation.Prepared) {
        XCTAssertThrowsError(try work(), line: line) { XCTAssertEqual(($0 as? Problem)?.message, message, line: line) }
    }

    private func picture(_ width: Int, _ height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.4, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
        return context.makeImage()!
    }

    private func png(_ width: Int, _ height: Int) throws -> Data {
        try XCTUnwrap(NSBitmapImageRep(cgImage: picture(width, height)).representation(using: .png, properties: [:]))
    }

    private func properties(_ data: Data) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    private func wait(_ description: String, line: UInt = #line, until condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !(await condition()) {
            if Date() >= deadline { XCTFail("Timed out waiting for \(description)", line: line); throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Carries a private pasteboard, so no real drag is needed.
private final class SyntheticDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    init(_ pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .init(x: 20, y: 20) }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}

private actor FilesRaven: NativeAccountRavenServing {
    nonisolated let supportsPrivacy = true
    nonisolated let chat: UUID
    private let accepts: Bool, vision: Bool, locality: NativeAccountRavenPrivacyLocality, holdUploads: Bool
    private var generation = "g", rows: [NativeAccountRavenThread.Message] = []
    private var startFailure: Error?, downloadsBroken = false
    private var downloadsHeld = false
    private(set) var downloads: [String] = []
    private var streams: [UUID: AsyncThrowingStream<NativeAccountRavenEvent, Error>.Continuation] = [:]
    private var noteOmitted: (@Sendable (NativeAccountRavenOmittedFiles) -> Void)?
    private var held: [CheckedContinuation<Void, Never>] = []
    private var uploadsClosed = false
    private(set) var starts: [NativeAccountRavenStart] = []
    private(set) var uploads: [NativeAccountRavenUpload] = []
    private(set) var cancelledUploads = 0

    init(accepts: Bool = true, vision: Bool = true, locality: NativeAccountRavenPrivacyLocality = .local,
         holdUploads: Bool = false, chat: UUID = UUID()) {
        self.accepts = accepts; self.vision = vision; self.locality = locality; self.holdUploads = holdUploads; self.chat = chat
    }

    func failStart(_ error: Error) { startFailure = error }
    func breakDownloads() { downloadsBroken = true }
    func holdDownloads(_ held: Bool) { downloadsHeld = held }
    func closeUploads() { uploadsClosed = true }
    func replaceConversation() { generation = "other"; rows = [] }
    func emit(_ run: UUID, _ sequence: Int, _ kind: NativeAccountRavenEvent.Kind) { streams[run]?.yield(.init(runID: run, seq: sequence, kind: kind)) }
    func omit(_ files: NativeAccountRavenOmittedFiles) { noteOmitted?(files) }
    func addHistory() {
        for (index, item) in [("mine.txt", "local", "home"), ("other.txt", "remote", "elsewhere"), ("same.txt", "remote", "destination")].enumerated() {
            let run = UUID()
            rows.append(.init(sequence: index * 2 + 1, runId: run, createdAt: 1, role: .user, text: "", model: nil,
                attachments: [.init(id: UUID().uuidString.lowercased(), name: item.0, type: "text/plain", size: 5)],
                attachmentRoute: .init(locality: item.1, destinationId: item.2)))
            rows.append(.init(sequence: index * 2 + 2, runId: run, createdAt: 2, role: .assistant, text: "Read it.", model: nil))
        }
    }

    func agents() async throws -> [NativeAccountRavenAgent] { [] }
    func privacy() async throws -> NativeAccountRavenPrivacyReview {
        .init(sessionScope: "scope", thread: .init(chatId: chat, generation: generation, headSequence: rows.count),
              context: .init(enabled: true, revision: 1),
              agents: [.init(id: "node", name: "Raven", status: .online, models: [
                .init(agentID: "node", id: "model", label: "Model", provider: "fixture", locality: locality,
                      destinationId: "destination", routeRevision: "r", readsPictures: vision)], defaultModelId: "model",
                             acceptsAttachments: accepts)])
    }
    func thread(generation: String?, after: Int?, before: Int?) async throws -> NativeAccountRavenThread {
        let reset = generation != nil && generation != self.generation
        return .init(chatId: chat, generation: self.generation, messages: rows.filter { reset || $0.sequence > (after ?? 0) },
                     headSequence: rows.count, hasOlder: false, hasMore: false, reset: reset, activeRunId: nil)
    }
    func clearThread(generation: String) async throws -> NativeAccountRavenThread {
        replaceConversation()
        return try await thread(generation: nil, after: nil, before: nil)
    }
    func start(_ request: NativeAccountRavenStart) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        starts.append(request)
        if let failure = startFailure { startFailure = nil; throw failure }
        let (stream, continuation) = AsyncThrowingStream<NativeAccountRavenEvent, Error>.makeStream()
        streams[request.runID] = continuation
        return stream
    }
    func start(_ request: NativeAccountRavenStart, onOmitted: @escaping @Sendable (NativeAccountRavenOmittedFiles) -> Void)
        async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        noteOmitted = onOmitted
        return try await start(request)
    }
    func resume(runID: UUID, after: Int, wireID: String?) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> { .init { _ in } }
    func decide(runID: UUID, approvalID: String, allow: Bool, wireID: String?) async throws -> Bool { allow }
    func stop(runID: UUID, wireID: String?) async throws {}
    func upload(_ description: NativeAccountRavenUpload, data: Data,
                progress: @escaping @Sendable (Double) -> Void) async throws -> NativeAccountRavenAttachment {
        uploads.append(description)
        while holdUploads {
            if uploadsClosed { throw CancellationError() }
            do { try await Task.sleep(for: .milliseconds(5)) } catch { cancelledUploads += 1; throw error }
        }
        return .init(id: UUID().uuidString.lowercased(), name: description.name, type: "text/plain", size: data.count)
    }
    func removeUpload(_ id: String, generation: String) async throws {}
    func download(_ attachment: NativeAccountRavenAttachment) async throws -> Data {
        downloads.append(attachment.id)
        while downloadsHeld { try await Task.sleep(for: .milliseconds(5)) }
        if downloadsBroken { throw NativeAccountRavenError.invalidResponse }
        return Data("<b>hi</b>".utf8)
    }
}

/// Answers file requests in this process. A nil answer leaves the request open.
private final class RavenFileServer: URLProtocol {
    typealias Answer = @Sendable (URLRequest, Data) -> (Int, [String: String], Data)?
    private static let lock = NSLock()
    nonisolated(unsafe) private static var answer: Answer = { _, _ in nil }
    nonisolated(unsafe) private static var seen: [(request: URLRequest, body: Data)] = []

    static func reset(_ value: @escaping Answer) { lock.withLock { answer = value; seen = [] } }
    static var requests: [(request: URLRequest, body: Data)] { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer[..<count])
            }
        }
        let answer = Self.lock.withLock { Self.seen.append((request, body)); return Self.answer }
        guard let (status, headers, data) = answer(request, body) else { return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
