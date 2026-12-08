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
                            sourceTruncated: Bool = false) throws -> NativeChatToolRecord {
        try NativeChatToolRecord(executionID: "mutation-source-test", callID: "call", sequence: 1,
            toolName: tool, relativePath: path, requestedAtMilliseconds: 1,
            outcome: NativeChatToolOutcome(status: status, observedAtMilliseconds: 2,
                output: NativeChatToolOutput(observedUTF8: output, sourceTruncated: sourceTruncated)),
            delivery: .delivered)
    }
}
