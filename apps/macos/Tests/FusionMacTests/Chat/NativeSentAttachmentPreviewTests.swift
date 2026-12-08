import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeSentAttachmentPreviewTests: XCTestCase {
    private func imageBytes() throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4,
            pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 16, bitsPerPixel: 32))
        bitmap.setColor(.red, atX: 0, y: 0)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func testImageSendReopensFromSavedMessageAfterComposerClears() async throws {
        let png = try imageBytes()
        let sourceRoot = URL(fileURLWithPath: "/private/tmp/fusion-image-send-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sourceRoot) }
        let source = sourceRoot.appendingPathComponent("figure.png")
        try png.write(to: source)
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatFolderThreadStorage(rootURL: fixture.root, owner: owner))
        await library.load()
        let thread = try await library.createThread()
        let runtime = SentPreviewRuntimeStub()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            configuration: { .init(provider: .developerDefault, supportsVision: true) }, library: library)
        pane.select(threadID: thread.id)
        pane.draft = "Review the image"
        for _ in 0..<200 {
            if pane.canSend { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(pane.canSend)
        pane.replaceComposerAttachments(try NativeComposerAttachment.admittingPickerSelection([source]),
            generation: pane.selectionGeneration)
        XCTAssertTrue(pane.send(), pane.errorMessage ?? "")
        let request = try await runtime.nextRequest()
        await runtime.emit(.completed(text: "Reviewed", finishReason: "stop", usage: nil),
            requestID: request.requestID)
        for _ in 0..<200 {
            if pane.state == .idle { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(pane.state, .idle)
        await library.drain(threadID: thread.id)
        XCTAssertTrue(pane.composerAttachments.isEmpty)
        let preview = try XCTUnwrap(pane.messages.first(where: { $0.role == .user })?.localAttachments?.first)
        let thumbnail = try XCTUnwrap(preview.previewImage)
        XCTAssertTrue(thumbnail.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
        XCTAssertLessThanOrEqual(thumbnail.count, NativeChatLocalAttachment.maximumPreviewBytes)
        XCTAssertNotNil(NSImage(data: thumbnail))
        let presented = pane.transcriptItems.compactMap { item -> NativeChatPaneMessage? in
            if case .message(let message, _) = item, message.role == .user { return message }
            return nil
        }.first
        XCTAssertEqual(presented?.localAttachments?.first?.previewImage, thumbnail)
        let reopened = try await NativeChatFolderStore(rootURL: fixture.root, ownerID: owner)
            .snapshot(threadID: thread.id)
        let saved = try XCTUnwrap(reopened.page.records.flatMap(\.messages).first(where: { $0.role == .user }))
        XCTAssertEqual(saved.localAttachments?.first?.previewImage, thumbnail)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains(sourceRoot.path))
        await pane.retire().value
    }

    func testSavedUserMessageReopensImageAndTextCardsAfterFolderReloadWithoutSyncingImage() async throws {
        let png = try imageBytes()
        let root = URL(fileURLWithPath: "/private/tmp/fusion-sent-attachment-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = LocalProfileID()
        let image = try NativeChatLocalAttachment(name: "figure.png", mediaType: "image/png",
            byteCount: png.count, previewImage: png)
        let text = try NativeChatLocalAttachment(name: "notes.txt", mediaType: "text/plain",
            byteCount: 12, previewImage: nil)
        let message = try NativeChatMessageRecord(role: .user, content: "Review these",
            createdAt: Date(timeIntervalSince1970: 1), composerAttachmentsIncluded: true,
            localAttachments: [image, text])
        let store = NativeChatFolderStore(rootURL: root, ownerID: owner)
        let created = try await store.create(metadata: .init(ownerID: owner,
            createdAtMilliseconds: 1_000), initialRecords: [
                .init(messages: [message], updatedAtMilliseconds: 1_000)
            ])
        let reopened = try await NativeChatFolderStore(rootURL: root, ownerID: owner)
            .snapshot(threadID: created.metadata.id)
        XCTAssertEqual(reopened.page.records.flatMap(\.messages).first?.localAttachments, [image, text])
        let wire = try await store.syncSnapshot(threadID: created.metadata.id)
        XCTAssertNil(try JSONEncoder().encode(wire).range(of: Data(png.base64EncodedString().utf8)))
    }

    func testLocalPreviewRejectsMismatchedAndOversizedImages() throws {
        let png = try imageBytes()
        XCTAssertThrowsError(try NativeChatLocalAttachment(name: "figure.png", mediaType: "image/png",
            byteCount: png.count, previewImage: Data("bad image".utf8)))
        XCTAssertThrowsError(try NativeChatLocalAttachment(name: "figure.png", mediaType: "image/png",
            byteCount: 800_001, previewImage: Data(repeating: 0, count: 800_001)))
        let image = try NativeChatLocalAttachment(name: "figure.png", mediaType: "image/png",
            byteCount: png.count, previewImage: png)
        XCTAssertThrowsError(try NativeChatMessageRecord(role: .assistant, content: "No",
            localAttachments: [image]))
    }
}

private actor SentPreviewRuntimeStub: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.register(request, continuation: continuation) }
        }
    }

    func cancel(requestID: String) async {
        streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled)
    }

    func nextRequest() async throws -> NativeRuntimeGenerateRequest {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            if let request = requests.first { return request }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeRuntimeError.cancelled
    }

    func emit(_ event: NativeRuntimeEvent, requestID: String) {
        streams[requestID]?.yield(event)
        if case .completed = event { streams.removeValue(forKey: requestID)?.finish() }
    }

    private func register(_ request: NativeRuntimeGenerateRequest,
                          continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request)
        streams[request.requestID] = continuation
    }
}
