import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexMutationSpecificationsTests: XCTestCase {
    func testFixedMutationSchemasMatchGrantAndNamespace() throws {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.mutationNames)
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration, capability: .reviewedMutations)
        let wrapper = try XCTUnwrap(NativeCodexWorkspaceToolSpecifications.specifications(catalog: catalog, namespace: "fusion").first)
        XCTAssertEqual(wrapper["type"] as? String, "namespace"); XCTAssertEqual(wrapper["name"] as? String, "fusion")
        let functions = try XCTUnwrap(wrapper["tools"] as? [[String: Any]])
        XCTAssertEqual(functions.compactMap { $0["name"] as? String }, NativeSubscriptionToolCatalog.mutationNames.map { "fusion_" + $0 })
        let expected: [String: Set<String>] = ["createFile": ["path", "text"], "replaceFile": ["path", "text", "expectedHash"],
            "editFile": ["path", "oldText", "newText", "expectedHash"], "createDirectory": ["path"],
            "movePath": ["path", "destination"], "trashPath": ["path"]]
        for function in functions {
            let name = String(try XCTUnwrap(function["name"] as? String).dropFirst("fusion_".count))
            let schema = try XCTUnwrap(function["inputSchema"] as? [String: Any])
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            XCTAssertEqual(Set(properties.keys), expected[name])
            XCTAssertEqual(Set(try XCTUnwrap(schema["required"] as? [String])), expected[name])
            XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
            XCTAssertEqual(function["deferLoading"] as? Bool, false)
        }
    }

    func testAllMutationArgumentsRejectUnexpectedNullAndMismatchedFields() throws {
        let hash = String(repeating: "a", count: 64)
        let valid: [(String, [String: Any])] = [
            ("createFile", ["path": "a", "text": ""]),
            ("replaceFile", ["path": "a", "text": "complete", "expectedHash": hash]),
            ("editFile", ["path": "a", "oldText": "old", "newText": "", "expectedHash": hash]),
            ("createDirectory", ["path": "folder"]), ("movePath", ["path": "a", "destination": "folder/b"]),
            ("trashPath", ["path": "folder/b"])
        ]
        for (tool, object) in valid {
            XCTAssertNoThrow(try NativeCodexWorkspaceToolSpecifications.validateArguments(object, tool: tool))
            for key in object.keys {
                var missing = object; missing.removeValue(forKey: key)
                XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(missing, tool: tool))
                var null = object; null[key] = NSNull()
                XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(null, tool: tool))
            }
            for (field, value) in [("grantId", "foreign" as Any), ("reviewID", "forged" as Any), ("command", "touch x" as Any), ("startLine", true as Any)] {
                var extra = object; extra[field] = value
                XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(extra, tool: tool))
            }
            for path in ["../escape", "/absolute", ".", "parent//file"] {
                var bad = object; bad["path"] = path
                XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(bad, tool: tool))
            }
        }
    }

    func testMutationTextLimitsCountUTF8BytesAndHashesRemainExact() throws {
        let atLimit = String(repeating: "é", count: 131072)
        XCTAssertNoThrow(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": "a", "text": atLimit], tool: "createFile"))
        for text in [atLimit + "x", "has\0null"] {
            XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": "a", "text": text], tool: "createFile"))
        }
        let hash = String(repeating: "a", count: 64)
        let fragment = String(repeating: "🌱", count: 4096)
        XCTAssertNoThrow(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": "a", "oldText": fragment, "newText": fragment, "expectedHash": hash], tool: "editFile"))
        for text in ["", fragment + "x"] {
            XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": "a", "oldText": text, "newText": "", "expectedHash": hash], tool: "editFile"))
        }
        for wrong in [hash.uppercased(), "abc", String(repeating: "g", count: 64)] {
            XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": "a", "text": "", "expectedHash": wrong], tool: "replaceFile"))
        }
    }
}
