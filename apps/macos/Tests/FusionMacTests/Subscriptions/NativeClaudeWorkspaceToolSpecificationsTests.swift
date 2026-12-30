import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeWorkspaceToolSpecificationsTests: XCTestCase {
    func testFixedSchemasExposeOnlyMCPReadNamesFieldsAndNativeBounds() throws {
        let specifications = try NativeClaudeWorkspaceToolSpecifications.specifications(
            catalog: catalog(NativeSubscriptionToolCatalog.readNames)
        )
        XCTAssertEqual(specifications.compactMap { $0["name"] as? String },
                       ["listDirectory", "readFile", "readFileRange", "searchFiles"])

        let expectedDescriptions = [
            "listDirectory": "List files and folders in the selected project. The result reports hasMore, totalEntries and limits.",
            "readFile": "Read a complete UTF-8 file of at most 256 KiB, with exact byte count and SHA-256.",
            "readFileRange": "Read a bounded line range, at most 16 KiB. Inspect truncated and nextStartLine to continue; hash describes the full file.",
            "searchFiles": "Search relative paths and bounded UTF-8 file contents for a literal case-insensitive query. Results report skipped files and scan limits."
        ]
        for specification in specifications {
            XCTAssertEqual(Set(specification.keys), ["name", "description", "inputSchema"])
            let name = try XCTUnwrap(specification["name"] as? String)
            XCTAssertEqual(specification["description"] as? String, expectedDescriptions[name])
            XCTAssertFalse(name.hasPrefix("fusion_"))
            for forbidden in ["type", "deferLoading", "namespace", "annotations", "readOnlyHint", "_meta", "model"] {
                XCTAssertNil(specification[forbidden], "Unexpected Claude MCP schema field: \(forbidden)")
            }

            let schema = try XCTUnwrap(specification["inputSchema"] as? [String: Any])
            XCTAssertEqual(Set(schema.keys), ["type", "properties", "required", "additionalProperties"])
            XCTAssertEqual(schema["type"] as? String, "object")
            XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            let path = try XCTUnwrap(properties["path"] as? [String: Any])
            XCTAssertEqual(path["type"] as? String, "string")
            XCTAssertEqual(path["maxLength"] as? Int, 1024)
            XCTAssertFalse(try XCTUnwrap(path["description"] as? String).isEmpty)
            let required = try XCTUnwrap(schema["required"] as? [String])

            switch name {
            case "readFileRange":
                XCTAssertEqual(Set(properties.keys), ["path", "startLine", "maxLines"])
                XCTAssertEqual(required, ["path", "startLine", "maxLines"])
                let start = try XCTUnwrap(properties["startLine"] as? [String: Any])
                let count = try XCTUnwrap(properties["maxLines"] as? [String: Any])
                XCTAssertEqual(start["type"] as? String, "integer")
                XCTAssertEqual(start["minimum"] as? Int, 1)
                XCTAssertEqual(start["maximum"] as? Int, 262145)
                XCTAssertEqual(count["type"] as? String, "integer")
                XCTAssertEqual(count["minimum"] as? Int, 1)
                XCTAssertEqual(count["maximum"] as? Int, 200)
            case "searchFiles":
                XCTAssertEqual(Set(properties.keys), ["path", "query"])
                XCTAssertEqual(required, ["path", "query"])
                let query = try XCTUnwrap(properties["query"] as? [String: Any])
                XCTAssertEqual(query["type"] as? String, "string")
                XCTAssertEqual(query["minLength"] as? Int, 1)
                XCTAssertEqual(query["maxLength"] as? Int, 256)
            default:
                XCTAssertEqual(Set(properties.keys), ["path"])
                XCTAssertEqual(required, ["path"])
            }
        }
    }

    func testCatalogIntersectionPreservesFixedOrderAndRejectsUngrantedTools() throws {
        let subset = try NativeClaudeWorkspaceToolSpecifications.specifications(
            catalog: catalog(["searchFiles", "readFile"])
        )
        XCTAssertEqual(subset.compactMap { $0["name"] as? String }, ["readFile", "searchFiles"])

        let broader = try catalog(["listDirectory", "readFile"], capability: .reviewedCommands)
        XCTAssertEqual(try NativeClaudeWorkspaceToolSpecifications.specifications(catalog: broader)
            .compactMap { $0["name"] as? String }, ["listDirectory", "readFile"])
        XCTAssertThrowsError(try catalog(["createFile", "runCommand"]))
        XCTAssertThrowsError(try catalog(["foreignRead"]))
    }

    func testAllFourArgumentKeysUseValidatedOptionalFields() throws {
        XCTAssertEqual(
            try key(#"{"path":"."}"#, tool: "listDirectory"),
            .init(pathUTF8: Data(".".utf8), queryUTF8: nil, startLine: nil, maxLines: nil, textUTF8: nil, expectedHashUTF8: nil, oldTextUTF8: nil, newTextUTF8: nil, destinationUTF8: nil, commandUTF8: nil, timeoutSeconds: nil)
        )
        XCTAssertEqual(
            try key(#"{"path":"Sources/App.swift"}"#, tool: "readFile"),
            .init(pathUTF8: Data("Sources/App.swift".utf8), queryUTF8: nil, startLine: nil, maxLines: nil, textUTF8: nil, expectedHashUTF8: nil, oldTextUTF8: nil, newTextUTF8: nil, destinationUTF8: nil, commandUTF8: nil, timeoutSeconds: nil)
        )
        XCTAssertEqual(
            try key(#"{"path":"Sources/App.swift","startLine":1,"maxLines":200}"#, tool: "readFileRange"),
            .init(pathUTF8: Data("Sources/App.swift".utf8), queryUTF8: nil, startLine: 1, maxLines: 200, textUTF8: nil, expectedHashUTF8: nil, oldTextUTF8: nil, newTextUTF8: nil, destinationUTF8: nil, commandUTF8: nil, timeoutSeconds: nil)
        )
        XCTAssertEqual(
            try key(#"{"path":".","query":"needle"}"#, tool: "searchFiles"),
            .init(pathUTF8: Data(".".utf8), queryUTF8: Data("needle".utf8), startLine: nil, maxLines: nil, textUTF8: nil, expectedHashUTF8: nil, oldTextUTF8: nil, newTextUTF8: nil, destinationUTF8: nil, commandUTF8: nil, timeoutSeconds: nil)
        )
        XCTAssertNoThrow(try key(#"{"path":"file.txt","startLine":262145,"maxLines":1}"#, tool: "readFileRange"))
    }

    func testOriginalJSONRejectsDuplicatesUnknownNullMissingAndWrongToolArguments() throws {
        for duplicate in [
            #"{"path":".","path":"other"}"#,
            #"{"path":".","\u0070ath":"other"}"#
        ] {
            XCTAssertThrowsError(try key(duplicate, tool: "listDirectory"))
        }

        let invalid: [(String, String)] = [
            ("listDirectory", #"{"path":".","query":"x"}"#),
            ("readFile", #"{"path":"a","text":"write"}"#),
            ("readFile", #"{"path":"a","command":"pwd"}"#),
            ("readFileRange", #"{"path":"a","startLine":1,"maxLines":2,"unexpected":false}"#),
            ("searchFiles", #"{"path":".","query":"x","unexpected":null}"#),
            ("listDirectory", #"{"path":null}"#),
            ("readFile", #"{}"#),
            ("readFileRange", #"{"path":"a","startLine":1}"#),
            ("searchFiles", #"{"path":".","query":null}"#),
            ("searchFiles", #"{"query":"x"}"#)
        ]
        for (tool, json) in invalid {
            XCTAssertThrowsError(try key(json, tool: tool), "\(tool): \(json)")
        }
        for tool in ["createFile", "replaceFile", "editFile", "movePath", "runCommand", "unknown"] {
            XCTAssertThrowsError(try key(#"{"path":"a"}"#, tool: tool), tool)
        }
        for malformed in [#"[]"#, #"null"#, #"{"path":"a"} trailing"#, #"{"path":"\uD800"}"#] {
            XCTAssertThrowsError(try key(malformed, tool: "readFile"), malformed)
        }
    }

    func testDecodedUTF8IdentityDistinguishesCanonicalUnicodeButIgnoresJSONSpelling() throws {
        let composedPath = try key(#"{"path":"é.txt"}"#, tool: "readFile")
        let decomposedPath = try key(#"{"path":"e\u0301.txt"}"#, tool: "readFile")
        XCTAssertNotEqual(composedPath, decomposedPath)
        XCTAssertNotEqual(composedPath.pathUTF8, decomposedPath.pathUTF8)

        let composedQuery = try key(#"{"path":".","query":"café"}"#, tool: "searchFiles")
        let decomposedQuery = try key(#"{"path":".","query":"cafe\u0301"}"#, tool: "searchFiles")
        XCTAssertNotEqual(composedQuery, decomposedQuery)
        XCTAssertNotEqual(composedQuery.queryUTF8, decomposedQuery.queryUTF8)

        let ordered = try key(
            #"{"path":"src/file.swift","startLine":1,"maxLines":2}"#,
            tool: "readFileRange"
        )
        let escapedAndReordered = try key(
            #" { "maxLines" : 2, "path" : "\u0073rc\/file.swift", "startLine" : 1 } "#,
            tool: "readFileRange"
        )
        XCTAssertEqual(ordered, escapedAndReordered)

        let literalEmoji = try key(#"{"path":".","query":"😀"}"#, tool: "searchFiles")
        let escapedEmoji = try key(#"{"query":"\uD83D\uDE00","path":"."}"#, tool: "searchFiles")
        XCTAssertEqual(literalEmoji, escapedEmoji)
    }

    func testNativeByteLimitsRemainAuthoritativeBeyondSchemaCharacterCounts() throws {
        let pathAtLimit = String(repeating: "é", count: 512)
        XCTAssertEqual(pathAtLimit.utf8.count, 1024)
        XCTAssertNoThrow(try jsonKey(["path": pathAtLimit], tool: "readFile"))
        XCTAssertThrowsError(try jsonKey(["path": pathAtLimit + "é"], tool: "readFile"))

        let queryAtLimit = String(repeating: "😀", count: 64)
        XCTAssertEqual(queryAtLimit.utf8.count, 256)
        XCTAssertNoThrow(try jsonKey(["path": ".", "query": queryAtLimit], tool: "searchFiles"))
        XCTAssertThrowsError(try jsonKey(["path": ".", "query": queryAtLimit + "😀"], tool: "searchFiles"))
        for query in ["", "line\nbreak", "zero\0byte", "format\u{200B}hidden"] {
            XCTAssertThrowsError(try jsonKey(["path": ".", "query": query], tool: "searchFiles"))
        }
        for path in ["", "/absolute", "../outside", "a/../outside", "a//b", "a\\b", "hidden\u{200B}path"] {
            XCTAssertThrowsError(try jsonKey(["path": path], tool: "listDirectory"))
        }
        XCTAssertThrowsError(try key(#"{"path":"."}"#, tool: "readFile"))
    }

    func testRangeRejectsBooleansFractionsStringsAndOutOfBoundsNumbers() throws {
        let invalidStart = ["true", "false", "1.5", "\"1\"", "0", "-1", "262146", "null"]
        for token in invalidStart {
            let json = "{\"path\":\"file.txt\",\"startLine\":\(token),\"maxLines\":1}"
            XCTAssertThrowsError(try key(json, tool: "readFileRange"), "startLine=\(token)")
        }
        let invalidCount = ["true", "false", "2.25", "\"2\"", "0", "-1", "201", "null"]
        for token in invalidCount {
            let json = "{\"path\":\"file.txt\",\"startLine\":1,\"maxLines\":\(token)}"
            XCTAssertThrowsError(try key(json, tool: "readFileRange"), "maxLines=\(token)")
        }
        XCTAssertNoThrow(try key(#"{"path":"file.txt","startLine":1,"maxLines":1}"#, tool: "readFileRange"))
        XCTAssertNoThrow(try key(#"{"path":"file.txt","startLine":262145,"maxLines":200}"#, tool: "readFileRange"))
    }

    func testExplicitMutationCatalogExposesExactNativeSchemasAndNeverCommands() throws {
        let all = NativeSubscriptionToolCatalog.readNames + NativeSubscriptionToolCatalog.mutationNames + ["runCommand"]
        let readOnly = try NativeClaudeWorkspaceToolSpecifications.specifications(catalog: catalog(all))
        XCTAssertEqual(readOnly.compactMap { $0["name"] as? String }, NativeSubscriptionToolCatalog.readNames)
        let specifications = try NativeClaudeWorkspaceToolSpecifications.specifications(
            catalog: catalog(Array(all.reversed()), capability: .reviewedMutations))
        XCTAssertEqual(specifications.compactMap { $0["name"] as? String },
                       NativeSubscriptionToolCatalog.readNames + ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath"])
        let expected: [String: [String]] = [
            "createFile": ["path", "text"], "replaceFile": ["path", "text", "expectedHash"],
            "editFile": ["path", "expectedHash", "oldText", "newText"], "createDirectory": ["path"],
            "movePath": ["path", "destination"], "trashPath": ["path"]
        ]
        for specification in specifications {
            let name = try XCTUnwrap(specification["name"] as? String)
            guard let required = expected[name] else { continue }
            XCTAssertEqual(Set(specification.keys), ["name", "description", "inputSchema"])
            let schema = try XCTUnwrap(specification["inputSchema"] as? [String: Any])
            XCTAssertEqual(schema["type"] as? String, "object")
            XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
            XCTAssertEqual(schema["required"] as? [String], required)
            let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
            XCTAssertEqual(Set(properties.keys), Set(required))
            XCTAssertTrue(properties.values.allSatisfy { $0["type"] as? String == "string" })
            XCTAssertEqual(properties["path"]?["maxLength"] as? Int, 1024)
            if required.contains("text") { XCTAssertEqual(properties["text"]?["maxLength"] as? Int, 262144) }
            if required.contains("destination") { XCTAssertEqual(properties["destination"]?["maxLength"] as? Int, 1024) }
            if required.contains("expectedHash") {
                XCTAssertEqual(properties["expectedHash"]?["minLength"] as? Int, 64)
                XCTAssertEqual(properties["expectedHash"]?["maxLength"] as? Int, 64)
                XCTAssertEqual(properties["expectedHash"]?["pattern"] as? String, "^[0-9a-f]{64}$")
            }
            if name == "editFile" {
                XCTAssertEqual(properties["oldText"]?["minLength"] as? Int, 1)
                XCTAssertEqual(properties["oldText"]?["maxLength"] as? Int, 16384)
                XCTAssertEqual(properties["newText"]?["maxLength"] as? Int, 16384)
            }
        }
        XCTAssertEqual(try NativeClaudeWorkspaceToolSpecifications.specifications(
            catalog: catalog(all, capability: .reviewedCommands)).compactMap { $0["name"] as? String },
            NativeSubscriptionToolCatalog.readNames + NativeSubscriptionToolCatalog.mutationNames + ["runCommand"])
        let subset = try NativeClaudeWorkspaceToolSpecifications.specifications(
            catalog: catalog(["movePath", "createFile"], capability: .reviewedMutations))
        XCTAssertEqual(subset.compactMap { $0["name"] as? String }, ["createFile", "movePath"])
    }

    func testAllMutationArgumentsRequireExactNativeFieldsAndOriginalStrictJSON() throws {
        for (tool, fields) in mutationArguments {
            XCTAssertNoThrow(try jsonKey(fields, tool: tool))
            for name in fields.keys {
                var missing = fields; missing.removeValue(forKey: name)
                XCTAssertThrowsError(try jsonKey(missing, tool: tool), "\(tool) missing \(name)")
                var null = fields; null[name] = NSNull()
                XCTAssertThrowsError(try jsonKey(null, tool: tool), "\(tool) null \(name)")
                var scalar = fields; scalar[name] = true
                XCTAssertThrowsError(try jsonKey(scalar, tool: tool), "\(tool) Boolean \(name)")
            }
            for extra in ["command", "timeoutSeconds", "query", "unexpected"] {
                var augmented = fields; augmented[extra] = "not admitted"
                XCTAssertThrowsError(try jsonKey(augmented, tool: tool), "\(tool) extra \(extra)")
            }
        }
        for json in [#"{"path":"a","text":"one","text":"two"}"#,
                     #"{"path":"a","text":"one","\u0074ext":"two"}"#] {
            XCTAssertThrowsError(try key(json, tool: "createFile"))
        }
        XCTAssertThrowsError(try key(#"{"path":"a","command":"pwd","text":"unexpected"}"#, tool: "runCommand"))
        XCTAssertNoThrow(try key(#"{"path":"a"}"#, tool: "trashPath"))
        let oversized = Data(repeating: 32, count: NativeSubscriptionToolArgumentLimits.perCallUTF8Bytes) + Data(#"{"path":"a","text":""}"#.utf8)
        XCTAssertThrowsError(try NativeClaudeWorkspaceToolSpecifications.argumentKey(oversized, tool: "createFile"))
    }

    func testMutationKeysCompareEveryTextFieldAsDecodedUTF8Bytes() throws {
        for (tool, fields) in mutationArguments {
            let baseline = try jsonKey(fields, tool: tool)
            for name in fields.keys {
                var changed = fields
                changed[name] = name == "expectedHash" ? String(repeating: "b", count: 64) : "different"
                XCTAssertNotEqual(baseline, try jsonKey(changed, tool: tool), "\(tool).\(name) was omitted from semantic identity")
                guard name != "expectedHash" else { continue }
                var composed = fields, decomposed = fields
                composed[name] = "é"; decomposed[name] = "e\u{0301}"
                XCTAssertNotEqual(try jsonKey(composed, tool: tool), try jsonKey(decomposed, tool: tool), "\(tool).\(name) normalized bytes")
            }
        }
        XCTAssertEqual(try key(#"{"path":"a","text":"é\n😀"}"#, tool: "createFile"),
                       try key(#" {"text":"\u00e9\n\uD83D\uDE00", "path":"\u0061"} "#, tool: "createFile"))
    }

    func testMutationByteBoundsEmptyContentAndHashValidationRemainNative() throws {
        let whole = String(repeating: "é", count: 131072)
        let fragment = String(repeating: "😀", count: 4096)
        let hash = String(repeating: "a", count: 64)
        for tool in ["createFile", "replaceFile"] {
            var fields: [String: Any] = ["path": "a", "text": whole]
            if tool == "replaceFile" { fields["expectedHash"] = hash }
            XCTAssertNoThrow(try jsonKey(fields, tool: tool))
            fields["text"] = whole + "é"; XCTAssertThrowsError(try jsonKey(fields, tool: tool))
            fields["text"] = ""; XCTAssertNoThrow(try jsonKey(fields, tool: tool))
            fields["text"] = "zero\0byte"; XCTAssertThrowsError(try jsonKey(fields, tool: tool))
        }
        var edit: [String: Any] = ["path": "a", "expectedHash": hash, "oldText": fragment, "newText": fragment]
        XCTAssertNoThrow(try jsonKey(edit, tool: "editFile"))
        for name in ["oldText", "newText"] {
            var tooLarge = edit; tooLarge[name] = fragment + "😀"
            XCTAssertThrowsError(try jsonKey(tooLarge, tool: "editFile"))
            tooLarge[name] = "zero\0byte"; XCTAssertThrowsError(try jsonKey(tooLarge, tool: "editFile"))
        }
        edit["newText"] = ""; XCTAssertNoThrow(try jsonKey(edit, tool: "editFile"))
        edit["oldText"] = ""; XCTAssertThrowsError(try jsonKey(edit, tool: "editFile"))
        for invalidHash in ["", String(repeating: "a", count: 63), String(repeating: "A", count: 64), String(repeating: "g", count: 64)] {
            XCTAssertThrowsError(try jsonKey(["path": "a", "text": "", "expectedHash": invalidHash], tool: "replaceFile"))
        }
        for invalidPath in [".", "/outside", "../outside", "a//b", "a\u{200B}"] {
            XCTAssertThrowsError(try jsonKey(["path": "a", "destination": invalidPath], tool: "movePath"))
            XCTAssertThrowsError(try jsonKey(["path": invalidPath], tool: "createDirectory"))
        }
    }

    func testExplicitCommandSchemaRequiresProviderCapabilityAndOriginalGrant() throws {
        let all = NativeSubscriptionToolCatalog.readNames + NativeSubscriptionToolCatalog.mutationNames + ["runCommand"]
        for capability in [NativeSubscriptionWorkspaceCapability.reads, .reviewedMutations] {
            let names = try NativeClaudeWorkspaceToolSpecifications.specifications(catalog: catalog(all, capability: capability))
                .compactMap { $0["name"] as? String }
            XCTAssertFalse(names.contains("runCommand"))
            XCTAssertEqual(names.contains("trashPath"), capability == .reviewedMutations)
        }
        let granted = try NativeClaudeWorkspaceToolSpecifications.specifications(catalog: catalog(all, capability: .reviewedCommands))
        XCTAssertEqual(granted.compactMap { $0["name"] as? String },
            NativeSubscriptionToolCatalog.readNames + NativeSubscriptionToolCatalog.mutationNames + ["runCommand"])
        let command = try XCTUnwrap(granted.last)
        XCTAssertEqual(Set(command.keys), ["name", "description", "inputSchema"])
        let schema = try XCTUnwrap(command["inputSchema"] as? [String: Any])
        XCTAssertEqual(schema["type"] as? String, "object")
        XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
        XCTAssertEqual(schema["required"] as? [String], ["path", "command"])
        let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
        XCTAssertEqual(Set(properties.keys), ["path", "command", "timeoutSeconds", "requestsNetwork"])
        XCTAssertEqual(properties["path"]?["maxLength"] as? Int, 1024)
        XCTAssertEqual(properties["command"]?["type"] as? String, "string")
        XCTAssertEqual(properties["command"]?["minLength"] as? Int, 1)
        XCTAssertEqual(properties["command"]?["maxLength"] as? Int, 8192)
        XCTAssertEqual(properties["timeoutSeconds"]?["type"] as? String, "integer")
        XCTAssertEqual(properties["timeoutSeconds"]?["minimum"] as? Int, 1)
        XCTAssertEqual(properties["timeoutSeconds"]?["maximum"] as? Int, 120)
        XCTAssertNil(properties["timeoutSeconds"]?["default"], "Only native execution resolves omitted timeout")
        let missingGrant = try NativeClaudeWorkspaceToolSpecifications.specifications(
            catalog: catalog(["readFile", "createFile"], capability: .reviewedCommands))
        XCTAssertEqual(missingGrant.compactMap { $0["name"] as? String }, ["readFile", "createFile"])
    }

    func testCommandArgumentsKeepNativeByteBoundsStrictFieldsAndOptionalTimeout() throws {
        let command = String(repeating: "😀", count: 2048)
        XCTAssertEqual(command.utf8.count, 8192)
        XCTAssertNoThrow(try jsonKey(["path": ".", "command": command], tool: "runCommand"))
        for invalid in ["", command + "x", "printf\0bad"] {
            XCTAssertThrowsError(try jsonKey(["path": ".", "command": invalid], tool: "runCommand"))
        }
        for timeout in [1, 30, 120] {
            XCTAssertEqual(try jsonKey(["path": ".", "command": "pwd", "timeoutSeconds": timeout], tool: "runCommand").timeoutSeconds, timeout)
        }
        for token in ["null", "true", "false", "0", "-1", "121", "1.5", "\"30\""] {
            XCTAssertThrowsError(try key("{\"path\":\".\",\"command\":\"pwd\",\"timeoutSeconds\":\(token)}", tool: "runCommand"))
        }
        let invalidFields: [[String: Any]] = [["path": "."], ["command": "pwd"], ["path": ".", "command": NSNull()],
            ["path": ".", "command": true], ["path": ".", "command": "pwd", "text": "extra"],
            ["path": "/outside", "command": "pwd"], ["path": "../outside", "command": "pwd"]]
        for fields in invalidFields {
            XCTAssertThrowsError(try jsonKey(fields, tool: "runCommand"))
        }
        for raw in [#"{"path":".","command":"pwd","command":"ls"}"#,
                    #"{"path":".","command":"pwd","\u0063ommand":"ls"}"#,
                    #"{"path":".","command":"pwd","timeoutSeconds":1,"timeoutSeconds":2}"#] {
            XCTAssertThrowsError(try key(raw, tool: "runCommand"))
        }
        let oversized = Data(repeating: 32, count: NativeSubscriptionToolArgumentLimits.perCallUTF8Bytes)
            + Data(#"{"path":".","command":"pwd"}"#.utf8)
        XCTAssertThrowsError(try NativeClaudeWorkspaceToolSpecifications.argumentKey(oversized, tool: "runCommand"))
    }

    func testCommandIdentityUsesExactDecodedBytesAndPreservesTimeoutPresence() throws {
        let omitted = try key(#"{"path":".","command":"printf café"}"#, tool: "runCommand")
        XCTAssertNil(omitted.timeoutSeconds)
        XCTAssertEqual(omitted.commandUTF8, Data("printf café".utf8))
        XCTAssertEqual(omitted, try key(#" {"command":"printf caf\u00e9","path":"\u002e"} "#, tool: "runCommand"))
        XCTAssertNotEqual(omitted, try key(#"{"path":".","command":"printf cafe\u0301"}"#, tool: "runCommand"))
        let explicit = try key(#"{"path":".","command":"printf café","timeoutSeconds":30}"#, tool: "runCommand")
        XCTAssertNotEqual(omitted, explicit, "Native default30 does not authorize source insertion/removal")
        XCTAssertEqual(explicit.timeoutSeconds, 30)
    }

    private var mutationArguments: [(String, [String: Any])] {
        let hash = String(repeating: "a", count: 64)
        return [("createFile", ["path": "a.txt", "text": "created"]),
                ("replaceFile", ["path": "a.txt", "text": "replaced", "expectedHash": hash]),
                ("editFile", ["path": "a.txt", "expectedHash": hash, "oldText": "before", "newText": "after"]),
                ("createDirectory", ["path": "folder"]), ("movePath", ["path": "a.txt", "destination": "b.txt"]),
                ("trashPath", ["path": "a.txt"])]
    }

    private func catalog(
        _ tools: [String],
        capability: NativeSubscriptionWorkspaceCapability = .reads
    ) throws -> NativeSubscriptionToolCatalog {
        let configuration = try NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(),
            tools: tools
        )
        return try NativeSubscriptionToolCatalog(configuration: configuration, capability: capability)
    }

    private func key(_ json: String, tool: String) throws -> NativeClaudeWorkspaceArgumentKey {
        try NativeClaudeWorkspaceToolSpecifications.argumentKey(Data(json.utf8), tool: tool)
    }

    private func jsonKey(_ value: [String: Any], tool: String) throws -> NativeClaudeWorkspaceArgumentKey {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        return try NativeClaudeWorkspaceToolSpecifications.argumentKey(data, tool: tool)
    }
}
