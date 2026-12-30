import Foundation
import XCTest
@testable import FusionMac

final class NativeTrashPathCatalogTests: XCTestCase {
    func testExactGrantAndProviderCapabilityExposePathOnlyDeleteOnBothNativeSubscriptions() throws {
        XCTAssertTrue(NativeWorkspaceToolLimits.approvalToolNames.contains("trashPath"))
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
            tools: ["readFile", "trashPath"])
        XCTAssertEqual(try NativeSubscriptionToolCatalog(configuration: configuration).names, ["readFile"])
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration, capability: .reviewedMutations)
        XCTAssertEqual(catalog.names, ["readFile", "trashPath"])
        for specifications in [NativeCodexWorkspaceToolSpecifications.specifications(catalog: catalog),
                               try NativeClaudeWorkspaceToolSpecifications.specifications(catalog: catalog)] {
            let tool = try XCTUnwrap(specifications.first {
                ["trashPath", "fusion_trashPath"].contains($0["name"] as? String ?? "")
            })
            let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
            XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
            XCTAssertEqual(schema["required"] as? [String], ["path"])
            XCTAssertEqual(Set(try XCTUnwrap(schema["properties"] as? [String: Any]).keys), ["path"])
        }
        XCTAssertNoThrow(try NativeCodexWorkspaceToolSpecifications.validateArguments(
            ["path": "notes/old.txt"], tool: "trashPath"))
        XCTAssertNoThrow(try NativeClaudeWorkspaceToolSpecifications.argumentKey(
            Data(#"{"path":"notes/old.txt"}"#.utf8), tool: "trashPath"))
        for arguments in [["path": "."], ["path": "../outside"],
                          ["path": "notes/old.txt", "reviewID": "forged"]] {
            XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(arguments, tool: "trashPath"))
        }
    }

    func testDeleteNeverInheritsOutsideEditAbsolutePathAdmission() throws {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
            tools: ["createFile", "trashPath"], allowsOutsideEdits: true)
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration, capability: .reviewedMutations)
        XCTAssertEqual(catalog.names, ["createFile", "trashPath"])
        XCTAssertFalse(catalog.allowsAbsolutePaths(for: "trashPath"))
        let codex = try XCTUnwrap(NativeCodexWorkspaceToolSpecifications.specifications(catalog: catalog)
            .first { $0["name"] as? String == "fusion_trashPath" })
        let claude = try XCTUnwrap(NativeClaudeWorkspaceToolSpecifications.specifications(catalog: catalog)
            .first { $0["name"] as? String == "trashPath" })
        for tool in [codex, claude] {
            let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            let path = try XCTUnwrap(properties["path"] as? [String: Any])
            XCTAssertFalse((path["description"] as? String ?? "").contains("absolute"))
        }
        XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(
            ["path": "/private/tmp/outside"], tool: "trashPath", allowAbsolutePaths: catalog.allowsAbsolutePaths(for: "trashPath")))
    }

    func testVerifiedDeleteReceiptIsExactAndCannotClaimAnotherPathOrCount() throws {
        let id = UUID().uuidString.lowercased()
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: id,
            toolName: "trashPath", arguments: .init(path: "notes/old.txt"))
        let recovery = ".fusion-agent-recovery-" + UUID().uuidString.lowercased()
        let receipt: [String: Any] = ["operation": "trashPath", "path": "notes/old.txt",
            "fileCount": 1, "directoryCount": 0, "byteCount": 7,
            "recoveryPath": recovery, "status": "verified"]
        func bytes(_ object: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        XCTAssertNoThrow(try NativeSubscriptionMutationReceipt.validate(bytes(receipt), call: call))
        for (key, value) in [("path", "notes/other.txt" as Any), ("operation", "moveFile" as Any),
                             ("fileCount", -1 as Any), ("fileCount", 129 as Any),
                             ("directoryCount", true as Any), ("byteCount", -1 as Any),
                             ("byteCount", 4_194_305 as Any), ("status", "pending" as Any),
                             ("recoveryPath", "../foreign" as Any), ("extra", "not native" as Any)] {
            var invalid = receipt; invalid[key] = value
            XCTAssertThrowsError(try NativeSubscriptionMutationReceipt.validate(bytes(invalid), call: call), key)
        }
        var empty = receipt; empty["fileCount"] = 0; empty["directoryCount"] = 0
        XCTAssertThrowsError(try NativeSubscriptionMutationReceipt.validate(bytes(empty), call: call))
    }
}
