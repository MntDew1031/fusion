import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import FusionMac

final class NativeComposerAttachmentTests: XCTestCase {
    private typealias Attachment = NativeComposerAttachment

    func testAttachmentChipBoundsItsWidthAndKeepsRemoveReachable() throws {
        let macos = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: macos.appendingPathComponent(
            "Sources/FusionMac/Views/ChatComposerAttachments.swift"), encoding: .utf8)
        let listStart = try XCTUnwrap(source.range(of: "struct NativeComposerAttachmentList:"))
        let listEnd = try XCTUnwrap(source.range(of: "struct NativeComposerContextInspector:",
            range: listStart.upperBound..<source.endIndex))
        let list = source[listStart.lowerBound..<listEnd.lowerBound]
        let label = try XCTUnwrap(list.range(of: "Label("))
        let remove = try XCTUnwrap(list.range(of: "Button(\"Remove ", range: label.upperBound..<list.endIndex))
        XCTAssertFalse(list[label.lowerBound..<remove.lowerBound].contains("fixedSize(horizontal: true"),
            "A long name must yield its excess width so Remove fits")
        XCTAssertTrue(list.contains(".frame(maxWidth: attachmentViewportWidth"),
            "An attachment chip must fit within the measured scroll viewport")
        XCTAssertTrue(list.contains(".onGeometryChange(for: CGFloat.self"),
            "Narrow panes must update the available width")
    }

    func testProjectSnapshotUsesNormalTextAttachmentLimitsAndRetainsOnlyBytes() throws {
        let initial = try Attachment.admittingProjectText(name: "source.swift",
            bytes: Data("let value = 1\n".utf8), existing: [])
        XCTAssertEqual(initial.first?.content, .text("let value = 1\n"))
        assertFailure(.duplicateName) {
            try Attachment.admittingProjectText(name: "SOURCE.swift", bytes: Data("x".utf8), existing: initial)
        }
        assertFailure(.unsupportedFormat) {
            try Attachment.admittingProjectText(name: "image.png", bytes: Data("x".utf8), existing: [])
        }
        assertFailure(.invalidText) {
            try Attachment.admittingProjectText(name: "bad.txt", bytes: Data([0xFF]), existing: [])
        }
        assertFailure(.fileTooLarge) {
            try Attachment.admittingProjectText(name: "large.txt",
                bytes: Data(repeating: 65, count: Attachment.Limits.maxTextBytes + 1), existing: [])
        }
    }

    func testSnapshotsOnlySelectedBytesAndRetainsNoSourcePath() throws {
        try withFixture { root in
            let selected = try write("selected.swift", Data("let value = 1\n".utf8), in: root)
            _ = try write("unselected.txt", Data("not attached".utf8), in: root)
            let attachments = try Attachment.admittingPickerSelection([selected])
            XCTAssertEqual(attachments.count, 1)
            let attachment = try XCTUnwrap(attachments.first)
            XCTAssertEqual(attachment.name, "selected.swift")
            XCTAssertEqual(attachment.content, .text("let value = 1\n"))
            XCTAssertEqual(attachment.byteCount, 14)
            XCTAssertEqual(attachment.mediaType, "text/plain")
            XCTAssertFalse(attachment.isImage)
            try Data("changed".utf8).write(to: selected)
            try FileManager.default.removeItem(at: selected)
            XCTAssertEqual(attachment.content, .text("let value = 1\n"))
            XCTAssertFalse(String(reflecting: attachment).contains(root.path))
            XCTAssertEqual(try Attachment.admittingPickerSelection([], existing: attachments), attachments)
        }
    }

    func testSupportedImageSignaturesAndDeclaredFormatsMatch() throws {
        try withFixture { root in
            let samples: [(String, Data, String)] = [
                ("image.png", Data([137, 80, 78, 71, 13, 10, 26, 10]), "image/png"),
                ("image.jpg", Data([255, 216, 255]), "image/jpeg"),
                ("image.gif", Data("GIF89a".utf8), "image/gif"),
                ("image.webp", Data("RIFF1234WEBP".utf8), "image/webp"),
            ]
            for (name, bytes, mediaType) in samples {
                let url = try write(name, bytes, in: root)
                let attachment = try XCTUnwrap(Attachment.admittingPickerSelection([url]).first)
                XCTAssertEqual(attachment.content, .image(bytes, mediaType: mediaType))
                XCTAssertEqual(attachment.mediaType, mediaType)
                XCTAssertEqual(attachment.byteCount, bytes.count)
                XCTAssertTrue(attachment.isImage)
                try Data("not an image".utf8).write(to: url)
                assertFailure(.invalidImage) { try Attachment.admittingPickerSelection([url]) }
            }
            let mismatched = try write("mismatch.png", Data([255, 216, 255]), in: root)
            assertFailure(.invalidImage) { try Attachment.admittingPickerSelection([mismatched]) }
        }
    }

    func testStrictUTF8AndSupportedTextTypes() throws {
        try withFixture { root in
            for (index, bytes) in [Data([0xFF]), Data([0xC0, 0xAF]), Data([0x61, 0, 0x62])].enumerated() {
                let url = try write("invalid-\(index).txt", bytes, in: root)
                assertFailure(.invalidText) { try Attachment.admittingPickerSelection([url]) }
            }
            let unicode = try write("unicode.md", Data("é🙂".utf8), in: root)
            let attachment = try XCTUnwrap(Attachment.admittingPickerSelection([unicode]).first)
            XCTAssertEqual(attachment.content, .text("é🙂"))
            XCTAssertEqual(attachment.byteCount, 6)
            XCTAssertEqual(attachment.mediaType, "text/markdown")
            let bomBytes = Data([0xEF, 0xBB, 0xBF]) + Data("text".utf8)
            let bomFile = try write("bom.txt", bomBytes, in: root)
            let bomAttachment = try XCTUnwrap(Attachment.admittingPickerSelection([bomFile]).first)
            XCTAssertEqual(bomAttachment.byteCount, bomBytes.count)
            XCTAssertEqual(bomAttachment.content, .text("\u{FEFF}text"))
            let dockerfile = try write("Dockerfile", Data(), in: root)
            XCTAssertEqual(try Attachment.admittingPickerSelection([dockerfile]).first?.content, .text(""))
            let unsupported = try write("document.pdf", Data("%PDF".utf8), in: root)
            assertFailure(.unsupportedFormat) { try Attachment.admittingPickerSelection([unsupported]) }
        }
    }

    func testPerFileLimitsIncludeExactBoundary() throws {
        try withFixture { root in
            let text = try write("text.txt", Data(repeating: 97, count: 160_000), in: root)
            XCTAssertEqual(try Attachment.admittingPickerSelection([text]).first?.byteCount, 160_000)
            try Data(repeating: 97, count: 160_001).write(to: text)
            assertFailure(.fileTooLarge) { try Attachment.admittingPickerSelection([text]) }
            let image = try write("image.jpg", jpegBytes(count: 800_000), in: root)
            XCTAssertEqual(try Attachment.admittingPickerSelection([image]).first?.byteCount, 800_000)
            try jpegBytes(count: 800_001).write(to: image)
            assertFailure(.fileTooLarge) { try Attachment.admittingPickerSelection([image]) }
        }
    }

    func testLargeScreenshotIsDownscaledInAspectAndEstimatedAsVisionInput() throws {
        try withFixture { root in
            let width = 3_000, height = 1_500
            var rng: UInt32 = 465
            var pixels = Data(count: width * height)
            pixels.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                for offset in 0..<buffer.count {
                    rng = rng &* 1_664_525 &+ 1_013_904_223
                    buffer[offset] = UInt8(truncatingIfNeeded: rng >> 24)
                }
            }
            let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
            let image = try XCTUnwrap(CGImage(width: width, height: height,
                bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                decode: nil, shouldInterpolate: true, intent: .defaultIntent))
            let png = NSMutableData()
            let writer = try XCTUnwrap(CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(writer, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(writer))
            XCTAssertGreaterThan(png.length, 2_000_000)

            let url = try write("screenshot.png", png as Data, in: root)
            let attachments = try Attachment.admittingPickerSelection([url])
            let attachment = try XCTUnwrap(attachments.first)
            guard case .image(let thumbnail, let mediaType) = attachment.content else {
                return XCTFail("Expected a resized image")
            }
            XCTAssertEqual(mediaType, "image/png")
            XCTAssertLessThanOrEqual(thumbnail.count, 800_000)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(thumbnail as CFData, nil))
            let resized = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertGreaterThan(resized.width, 1_000)
            XCTAssertLessThanOrEqual(resized.width, 1_568)
            XCTAssertEqual(Double(resized.width) / Double(resized.height), 2, accuracy: 0.01)
            let policy = try NativeChatContextBudgetPolicy.resolve(
                NativeModelContextCapacity(limit: 16_384, provenance: .advertised), purpose: .conversation)
            let preview = NativeComposerContextPreview(prompt: "Describe the screenshot.", attachments: attachments,
                history: .init([]), policy: policy)
            XCTAssertGreaterThan(preview.attachments, 0)
            XCTAssertLessThan(preview.attachments, 5_000)
            XCTAssertFalse(preview.needsCompaction)
        }
    }

    func testAggregateByteLimitAndExistingSnapshotsAreAtomic() throws {
        try withFixture { root in
            let image = try write("image.jpg", jpegBytes(count: 800_000), in: root)
            var urls = [image]
            for index in 0..<3 {
                urls.append(try write("text-\(index).txt", Data(repeating: 97, count: 150_000), in: root))
            }
            let existing = try Attachment.admittingPickerSelection(urls)
            XCTAssertEqual(existing.reduce(0) { $0 + $1.byteCount }, 1_250_000)
            let extra = try write("extra.txt", Data([97]), in: root)
            assertFailure(.totalTooLarge) { try Attachment.admittingPickerSelection([extra], existing: existing) }
            XCTAssertEqual(existing.count, 4)
            XCTAssertEqual(existing.first?.content, .image(jpegBytes(count: 800_000), mediaType: "image/jpeg"))
            assertFailure(.totalTooLarge) { try Attachment.admittingPickerSelection(urls + [extra]) }
        }
    }

    func testFileAndImageCountLimitsIncludeExistingSelection() throws {
        try withFixture { root in
            let urls = try (0..<13).map { try write("text-\($0).txt", Data(), in: root) }
            let existing = try Attachment.admittingPickerSelection(Array(urls.prefix(12)))
            XCTAssertEqual(existing.count, 12)
            assertFailure(.tooManyFiles) { try Attachment.admittingPickerSelection(urls) }
            assertFailure(.tooManyFiles) { try Attachment.admittingPickerSelection([urls[12]], existing: existing) }
            let images = try (0..<4).map { try write("image-\($0).jpg", jpegBytes(count: 3), in: root) }
            let selectedImages = try Attachment.admittingPickerSelection(Array(images.prefix(3)))
            XCTAssertEqual(selectedImages.count, 3)
            assertFailure(.tooManyImages) { try Attachment.admittingPickerSelection(images) }
            assertFailure(.tooManyImages) { try Attachment.admittingPickerSelection([images[3]], existing: selectedImages) }
        }
    }

    func testDuplicateNamesAcrossFoldersAndExistingSelectionAreRejected() throws {
        try withFixture { root in
            let first = try write("source.txt", Data(), in: root)
            let child = root.appendingPathComponent("child")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            let second = try write("SOURCE.txt", Data(), in: child)
            assertFailure(.duplicateName) { try Attachment.admittingPickerSelection([first, second]) }
            let existing = try Attachment.admittingPickerSelection([first])
            assertFailure(.duplicateName) { try Attachment.admittingPickerSelection([second], existing: existing) }
            assertFailure(.duplicateName) { try Attachment.admittingPickerSelection([], existing: existing + existing) }
        }
    }

    func testLinksDirectoriesFIFOsAndRemoteURLsAreRejected() throws {
        try withFixture { root in
            let real = try write("real.txt", Data("fixture".utf8), in: root)
            let link = root.appendingPathComponent("link.txt")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
            assertFailure(.unreadableFile) { try Attachment.admittingPickerSelection([link]) }
            let directory = root.appendingPathComponent("folder.txt")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            assertFailure(.unreadableFile) { try Attachment.admittingPickerSelection([directory]) }
            let linkedParent = root.appendingPathComponent("linked-parent")
            try FileManager.default.createSymbolicLink(at: linkedParent, withDestinationURL: root)
            assertFailure(.unreadableFile) { try Attachment.admittingPickerSelection([linkedParent.appendingPathComponent("real.txt")]) }
            let fifo = root.appendingPathComponent("fifo.txt")
            XCTAssertEqual(Darwin.mkfifo(fifo.path, 0o600), 0)
            assertFailure(.unreadableFile) { try Attachment.admittingPickerSelection([fifo]) }
            let remote = try XCTUnwrap(URL(string: "https://example.invalid/file.txt"))
            assertFailure(.unreadableFile) { try Attachment.admittingPickerSelection([remote]) }
            let invalidName = try write("unsafe\\name.txt", Data(), in: root)
            assertFailure(.invalidName) { try Attachment.admittingPickerSelection([invalidName]) }
        }
    }

    private func withFixture(_ body: (URL) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("NativeComposerAttachmentTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func write(_ name: String, _ bytes: Data, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    private func jpegBytes(count: Int) -> Data {
        Data([255, 216, 255]) + Data(repeating: 0, count: count - 3)
    }

    private func assertFailure(
        _ expected: Attachment.AdmissionError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () throws -> [Attachment]
    ) {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            XCTAssertEqual(error as? Attachment.AdmissionError, expected, file: file, line: line)
        }
    }
}
