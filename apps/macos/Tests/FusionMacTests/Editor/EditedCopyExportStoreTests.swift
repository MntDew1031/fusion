import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class EditedCopyExportStoreTests: XCTestCase {
    func testCreatePurposeUsesExactNameAndCanCreateEmptyFile() async throws {
        let writer = ExportWriterProbe(outcome: .exported)
        let chooser = ExportChooserProbe(destination: URL(fileURLWithPath: "/tmp/new.txt"))
        let store = EditedCopyExportStore(chooser: chooser, writer: writer)
        store.createFile(bytes: Data(), suggestedName: "Untitled")
        try await waitUntilSettled(store)
        XCTAssertEqual(store.phase, .created("new.txt"))
        XCTAssertEqual(store.purpose, .createFile)
        XCTAssertEqual(NativeEditedCopyDestinationChooser.suggestedName("Untitled", purpose: .createFile), "Untitled")
        let call = await writer.lastCall()
        XCTAssertEqual(call?.bytes, Data())
    }

    func testUnverifiedCreationOutcomeCannotAdoptSourceOrCleanDraft() async throws {
        let store = EditedCopyExportStore(
            chooser: ExportChooserProbe(destination: URL(fileURLWithPath: "/tmp/new.txt")),
            writer: ExportWriterProbe(outcome: .exported))
        let buffer = EditorBufferStore(document: EditorDocument(baseline: try EditorTextCodec.decode(Data())),
                                       displayName: "Untitled", copyExport: store)
        defer { buffer.session.dispose() }
        try buffer.session.replaceText("created text")
        buffer.createFile()
        try await waitUntilSettled(store)
        XCTAssertEqual(store.phase, .created("new.txt"))
        XCTAssertNil(buffer.document.source)
        XCTAssertEqual(buffer.document.baseline.bytes, Data())
        XCTAssertTrue(buffer.isModified)
        XCTAssertTrue(buffer.session.undo())
        XCTAssertEqual(buffer.document.text, "")
    }

    func testClosingDraftDuringPickerPreventsWriterAdmission() async throws {
        let writer = ExportWriterProbe(outcome: .exported)
        var buffer: EditorBufferStore!
        defer { buffer = nil }
        let chooser = ExportChooserProbe(destination: URL(fileURLWithPath: "/tmp/new.txt"),
                                         callback: { buffer.session.dispose() })
        let store = EditedCopyExportStore(chooser: chooser, writer: writer)
        buffer = EditorBufferStore(document: EditorDocument(baseline: try EditorTextCodec.decode(Data())),
                                   displayName: "Untitled", copyExport: store)
        buffer.createFile()
        XCTAssertEqual(store.phase, .idle)
        let calls = await writer.calls()
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(buffer.session.isClosed)
    }

    func testPickerReturningAfterOwnerInvalidationDoesNotWrite() async {
        let writer = ExportWriterProbe(outcome: .exported)
        let store = EditedCopyExportStore(
            chooser: ExportChooserProbe(destination: URL(fileURLWithPath: "/tmp/new.txt")), writer: writer)
        store.createFile(bytes: Data("draft".utf8), suggestedName: "Untitled", isCurrent: { false })
        XCTAssertEqual(store.phase, .idle)
        let calls = await writer.calls()
        XCTAssertEqual(calls, 0)
    }

    func testCreateCollisionAndUncertaintyNeverReportCreated() async throws {
        for outcome in [EditedCopyWriteOutcome.destinationExists, .uncertain, .cancelled] {
            let store = EditedCopyExportStore(
                chooser: ExportChooserProbe(destination: URL(fileURLWithPath: "/tmp/new.txt")),
                writer: ExportWriterProbe(outcome: outcome))
            store.createFile(bytes: Data("draft".utf8), suggestedName: "Untitled")
            try await waitUntilSettled(store)
            XCTAssertEqual(store.phase, outcome == .destinationExists ? .destinationExists : outcome == .uncertain ? .uncertain : .idle)
        }
    }
    func testSuggestedNameRetainsExtension() {
        XCTAssertEqual(NativeEditedCopyDestinationChooser.copyName(for: "Feature.swift"), "Feature copy.swift")
        XCTAssertEqual(NativeEditedCopyDestinationChooser.copyName(for: "README"), "README copy")
        XCTAssertEqual(NativeEditedCopyDestinationChooser.copyName(for: ".env"), ".env copy")
    }

    func testCancellationReturnsToIdleWithoutWriter() async {
        let writer = ExportWriterProbe(outcome: .exported)
        let store = EditedCopyExportStore(chooser: ExportChooserProbe(destination: nil), writer: writer)

        store.export(bytes: Data("draft".utf8), suggestedName: "draft.md")

        XCTAssertEqual(store.phase, .idle)
        let callCount = await writer.calls()
        XCTAssertEqual(callCount, 0)
    }

    func testExactBytesReachWriterAndSuccessNamesOnlyTheFile() async throws {
        let destination = URL(fileURLWithPath: "/private/tmp/secret-parent/result.md")
        let writer = ExportWriterProbe(outcome: .exported)
        let store = EditedCopyExportStore(chooser: ExportChooserProbe(destination: destination), writer: writer)

        store.export(bytes: Data("draft\r\n".utf8), suggestedName: "draft.md")
        try await waitUntilSettled(store)

        XCTAssertEqual(store.phase, .exported("result.md"))
        let recorded = await writer.lastCall()
        let call = try XCTUnwrap(recorded)
        XCTAssertEqual(call.bytes, Data("draft\r\n".utf8))
        XCTAssertEqual(call.destination, destination)
    }

    func testDestinationCollisionIsVisibleAndDismissible() async throws {
        let writer = ExportWriterProbe(outcome: .destinationExists)
        let store = EditedCopyExportStore(
            chooser: ExportChooserProbe(destination: URL(fileURLWithPath: "/tmp/existing.md")),
            writer: writer)

        store.export(bytes: Data("draft".utf8), suggestedName: "draft.md")
        try await waitUntilSettled(store)
        XCTAssertEqual(store.phase, .destinationExists)
        store.dismissStatus()
        XCTAssertEqual(store.phase, .idle)
    }

    func testRealWriterCreatesNewExactCopyAndRefusesReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("copy.md")
        let writer = AtomicEditedCopyWriter()
        let bytes = Data([0xEF, 0xBB, 0xBF]) + Data("hello\r\n".utf8)

        let first = await writer.writeNewCopy(bytes, to: destination)
        XCTAssertEqual(first, .exported)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        let second = await writer.writeNewCopy(Data("replacement".utf8), to: destination)
        XCTAssertEqual(second, .destinationExists)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }

    func testRealWriterExportsAnEmptyDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("empty.txt")

        let outcome = await AtomicEditedCopyWriter().writeNewCopy(Data(), to: destination)
        XCTAssertEqual(outcome, .exported)
        XCTAssertEqual(try Data(contentsOf: destination), Data())
    }

    func testRealWriterRefusesAnExistingDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = root.appendingPathComponent("existing", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let outcome = await AtomicEditedCopyWriter().writeNewCopy(Data("draft".utf8), to: destination)
        XCTAssertEqual(outcome, .destinationExists)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    private func waitUntilSettled(_ store: EditedCopyExportStore) async throws {
        for _ in 0..<100 where store.isBusy { await Task.yield() }
        if store.isBusy { throw ExportTestError.timeout }
    }
}

private enum ExportTestError: Error { case timeout }

@MainActor
private struct ExportChooserProbe: EditedCopyDestinationChoosing {
    let destination: URL?
    var callback: () -> Void = {}
    func chooseDestination(suggestedName: String, purpose: EditedCopyPurpose) -> URL? {
        callback()
        return destination
    }
}

private actor ExportWriterProbe: EditedCopyWriting {
    struct Call: Equatable { let bytes: Data; let destination: URL }
    let outcome: EditedCopyWriteOutcome
    private var recorded: [Call] = []
    init(outcome: EditedCopyWriteOutcome) { self.outcome = outcome }
    func writeNewCopy(_ bytes: Data, to destination: URL) async -> EditedCopyWriteOutcome {
        recorded.append(Call(bytes: bytes, destination: destination))
        return outcome
    }
    func calls() -> Int { recorded.count }
    func lastCall() -> Call? { recorded.last }
}
