import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ChatToolMutationFileReferenceTests: XCTestCase {
    func testCompletedMutationReceiptsRetainExactRelativeFileIdentity() throws {
        let path = "src/100%2E Cafe\u{301}.swift"
        for tool in ["createFile", "replaceFile", "editFile"] {
            let record = try makeRecord(tool: tool, path: path, output: receipt(path: path))
            let reference = try XCTUnwrap(ChatToolMutationFileReference.parse(record))
            XCTAssertEqual(reference.relativeComponents, ["src", "100%2E Cafe\u{301}.swift"])
            XCTAssertEqual(reference.internalURL.absoluteString,
                           "fusion-project-file://reference/src/100%252E%20Cafe%CC%81.swift")
        }
    }

    func testOnlyCompleteMatchingNativeMutationReceiptsOfferFileAction() throws {
        let valid = try receipt(path: "src/file.swift")
        XCTAssertNil(ChatToolMutationFileReference.parse(try makeRecord(tool: "readFile", output: valid)))
        XCTAssertNil(ChatToolMutationFileReference.parse(try makeRecord(tool: "createFile", status: .failed, output: valid)))
        XCTAssertNil(ChatToolMutationFileReference.parse(try makeRecord(tool: "editFile", status: .unknown, output: valid)))
        let pending = try NativeChatToolRecord(executionID: "mutation-source-test", callID: "pending", sequence: 1,
            toolName: "editFile", relativePath: "src/file.swift", requestedAtMilliseconds: 1)
        XCTAssertNil(ChatToolMutationFileReference.parse(pending))
        XCTAssertNil(ChatToolMutationFileReference.parse(try makeRecord(tool: "replaceFile", output: "not JSON")))
        XCTAssertNil(ChatToolMutationFileReference.parse(try makeRecord(tool: "replaceFile", output: "{\"path\":\"src/file.swift\"}")))
        XCTAssertNil(ChatToolMutationFileReference.parse(try makeRecord(tool: "replaceFile", output: receipt(path: "src/other.swift"))))
        XCTAssertNil(ChatToolMutationFileReference.parse(try makeRecord(
            tool: "editFile", path: "src/Cafe\u{301}.swift", output: receipt(path: "src/Caf\u{E9}.swift"))))
        XCTAssertNil(ChatToolMutationFileReference.parse(try makeRecord(tool: "editFile", output: valid, sourceTruncated: true)))
        XCTAssertNil(ChatToolMutationFileReference.parse(try makeRecord(tool: "createFile", path: ".", output: receipt(path: "."))))
        let oversized = valid + String(repeating: " ", count: NativeChatToolOutput.maximumExcerptBytes)
        XCTAssertNil(ChatToolMutationFileReference.parse(try makeRecord(tool: "editFile", output: oversized)))
    }

    func testCompactResultNamesOnlyVerifiedWritesFromItsOwnReply() throws {
        let create = try makeRecord(tool: "createFile", path: "packing.md", output: receipt(path: "packing.md"), callID: "create", sequence: 1)
        let replace = try makeRecord(tool: "replaceFile", path: "src/list.txt", output: receipt(path: "src/list.txt"), callID: "replace", sequence: 2)
        let edit = try makeRecord(tool: "editFile", path: "src/notes.txt", output: receipt(path: "src/notes.txt"), callID: "edit", sequence: 3)
        let unrelated = try makeRecord(tool: "createFile", path: "other.txt", output: receipt(path: "other.txt"),
                                       executionID: "other-reply", callID: "other")
        let rows = [create, replace, edit, unrelated].map { ChatToolRowPresentation(record: $0, executionStatus: .complete) }
        let items: [NativeChatTranscriptItem] = [.toolHistory(id: "mutation-source-test", rows: rows)]
        let results = ChatToolMutationResultPresentation.results(for: "mutation-source-test", in: items)
        XCTAssertEqual(results.map(\.label), ["packing.md created", "src/list.txt updated", "src/notes.txt updated"])
        XCTAssertEqual(results.map(\.expandedLabel), ["File created: packing.md", "File updated: src/list.txt", "File updated: src/notes.txt"])
        XCTAssertEqual(results.map(\.record), [create, replace, edit])
        XCTAssertEqual(results.first?.reference, ChatToolMutationFileReference.parse(create))
        XCTAssertTrue(ChatToolMutationResultPresentation.results(for: "old-reply", in: items).isEmpty)
    }

    func testCompactResultRejectsFailedAndUnverifiedReceipts() throws {
        let valid = try receipt(path: "packing.md")
        let cases = [
            try makeRecord(tool: "createFile", path: "packing.md", status: .failed, output: valid),
            try makeRecord(tool: "replaceFile", path: "packing.md", output: receipt(path: "elsewhere.md")),
            try makeRecord(tool: "editFile", path: "packing.md", output: valid, sourceTruncated: true),
            try makeRecord(tool: "runCommand", path: "packing.md", output: valid),
        ]
        for record in cases {
            XCTAssertNil(ChatToolMutationResultPresentation(row: .init(record: record, executionStatus: .complete)))
        }
    }

    private func receipt(path: String) throws -> String {
        let object: [String: Any] = [
            "path": path,
            "byteCount": 0,
            "sha256": String(repeating: "0", count: 64),
            "recoveryPath": ".fusion-agent-recovery-00000000-0000-0000-0000-000000000000",
            "status": "written-and-verified",
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func makeRecord(tool: String, path: String = "src/file.swift",
                            status: NativeChatToolOutcomeStatus = .completed, output: String,
                            sourceTruncated: Bool = false, executionID: String = "mutation-source-test",
                            callID: String = "call", sequence: Int = 1) throws -> NativeChatToolRecord {
        try NativeChatToolRecord(executionID: executionID, callID: callID, sequence: sequence,
            toolName: tool, relativePath: path, requestedAtMilliseconds: 1,
            outcome: NativeChatToolOutcome(status: status, observedAtMilliseconds: 2,
                output: NativeChatToolOutput(observedUTF8: output, sourceTruncated: sourceTruncated)),
            delivery: .delivered)
    }
}
