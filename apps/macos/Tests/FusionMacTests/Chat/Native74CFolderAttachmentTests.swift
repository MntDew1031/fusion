import Foundation
import XCTest
@testable import FusionMac

final class Native74CFolderAttachmentTests: XCTestCase {
    func testFolderCopiesBytesUnderDistinctRelativePathsAndKeepsExistingAttachmentIDs() throws {
        let root = try fixture()
        let selected = root.appendingPathComponent("Project", isDirectory: true)
        for folder in ["first", "second"] {
            let target = selected.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try Data(folder.utf8).write(to: target.appendingPathComponent("same.txt"))
        }
        let standalone = root.appendingPathComponent("standalone.txt")
        try Data("standalone".utf8).write(to: standalone)
        let existing = try NativeComposerAttachment.admittingPickerSelection([standalone])
        let attachments = try NativeComposerAttachment.admittingPickerSelection([selected], existing: existing, includeFolders: true)
        XCTAssertEqual(attachments.first, existing.first)
        XCTAssertEqual(attachments.map(\.name), ["standalone.txt", "Project/first/same.txt", "Project/second/same.txt"])
        XCTAssertEqual(attachments.dropFirst().map(\.content), [.text("first"), .text("second")])
    }

    func testFolderRefusesLinksAndOverCapacityWithoutPublishingAPartialSelection() throws {
        let root = try fixture()
        let selected = root.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        let sibling = root.appendingPathComponent("sibling.txt")
        try Data("outside".utf8).write(to: sibling)
        try FileManager.default.createSymbolicLink(at: selected.appendingPathComponent("outside.txt"), withDestinationURL: sibling)
        XCTAssertThrowsError(try NativeComposerAttachment.admittingPickerSelection([selected], includeFolders: true)) {
            XCTAssertEqual($0 as? NativeComposerAttachment.AdmissionError, .unreadableFile)
        }
        let many = root.appendingPathComponent("Many", isDirectory: true)
        try FileManager.default.createDirectory(at: many, withIntermediateDirectories: false)
        for number in 0...NativeComposerAttachment.Limits.maxFiles {
            try Data("bounded fixture".utf8).write(to: many.appendingPathComponent("\(number).txt"))
        }
        XCTAssertThrowsError(try NativeComposerAttachment.admittingPickerSelection([many], includeFolders: true)) {
            XCTAssertEqual($0 as? NativeComposerAttachment.AdmissionError, .tooManyFiles)
        }
    }

    @MainActor
    func testFolderLabelsAreVisibleInTheComposerContextInspector() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let root = try fixture().appendingPathComponent("Synthetic Project", isDirectory: true)
        let child = root.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: child.appendingPathComponent("main.txt"))
        let attachments = try NativeComposerAttachment.admittingPickerSelection([root], includeFolders: true)
        let chat = NativeChatPaneStore(paneID: UUID(), runtime: IdleRuntime(), provider: .developerDefault)
        chat.replaceComposerAttachments(attachments, generation: chat.selectionGeneration)
        try await Native74CVisualEvidence.capture(
            NativeComposerContextInspector(chat: chat, preview: .init(prompt: "", attachments: attachments,
                history: nil, policy: nil)), labels: ["Synthetic Project/Sources/main.txt"],
            name: "folder-attachment")
    }

    private struct IdleRuntime: NativeChatRuntime {
        func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
            AsyncThrowingStream { $0.finish() }
        }
        func cancel(requestID: String) async {}
    }

    private func fixture() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-74c-folder-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return root
    }
}
