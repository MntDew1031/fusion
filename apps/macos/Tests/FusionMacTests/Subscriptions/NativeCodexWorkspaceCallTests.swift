import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceCallTests: XCTestCase {
    private let session = UUID()
    private func scope(thread: String = "thread", turn: String = "turn") throws -> NativeSubscriptionVendorScope {
        .codex(session: session, thread: try .init(thread), turn: try .init(turn))
    }
    private func catalog(_ tools: [String] = NativeSubscriptionToolCatalog.readNames) throws -> NativeSubscriptionToolCatalog {
        try .init(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: tools, projectName: "Fixture"))
    }
    private func frame(id: String = "0", thread: String = #""thread""#, turn: String = #""turn""#,
                       call: String = #""call""#, tool: String = "fusion_readFile", arguments: String = #"{"path":"a.txt"}"#,
                       extra: String = "") -> Data {
        Data("{\"id\":\(id),\"method\":\"item/tool/call\",\"params\":{\"threadId\":\(thread),\"turnId\":\(turn),\"callId\":\(call),\"tool\":\"\(tool)\",\"arguments\":\(arguments)\(extra)}}".utf8)
    }
    private func decode(_ data: Data) throws -> NativeSubscriptionVendorCall {
        try NativeCodexWorkspaceCall.decode(data, scope: scope(), catalog: catalog())
    }

    func testAdditiveEnvelopeNeverChangesConsumedToolIdentity() throws {
        let scopes = try scope(), tools = try catalog()
        for extra in [",\"futureTelemetry\":17", ",\"permissionGrant\":true"] {
            XCTAssertNoThrow(try NativeCodexWorkspaceCall.decode(frame(extra: extra),
                scope: scopes, catalog: tools, acceptsAdditiveFields: true))
        }
        let outer = String(decoding: frame(), as: UTF8.self)
            .replacingOccurrences(of: "{\"id\":", with: "{\"futureAuthority\":true,\"id\":")
        XCTAssertNoThrow(try NativeCodexWorkspaceCall.decode(Data(outer.utf8),
            scope: scopes, catalog: tools, acceptsAdditiveFields: true))
        XCTAssertEqual(try NativeCodexWorkspaceCall.decode(frame(), scope: scopes, catalog: tools,
            acceptsAdditiveFields: true).identity.scope, scopes)
    }

    func testPinnedCallbackRetainsOriginalArgumentsAndExactScope() throws {
        let args = #"{ "path" : "e\u0301/😀.txt", "startLine": 1e0, "maxLines": 2 }"#
        let call = try decode(frame(tool: "fusion_readFileRange", arguments: args, extra: ",\"namespace\":null"))
        XCTAssertEqual(call.argumentsJSON, Data(args.utf8))
        XCTAssertEqual(call.nativeToolName, "readFileRange")
        XCTAssertEqual(call.identity.scope, try scope())
        XCTAssertEqual(call.identity.rpc, .integer(0))
        XCTAssertNil(call.identity.message); XCTAssertNil(call.identity.outerControl)
    }

    func testRPCIDsRemainTypedAndNeverPassThroughFloatingPoint() throws {
        XCTAssertNotEqual(try decode(frame(id: "0")).identity.rpc, try decode(frame(id: #""0""#)).identity.rpc)
        XCTAssertEqual(try decode(frame(id: String(Int64.max))).identity.rpc, .integer(Int64.max))
        XCTAssertEqual(try decode(frame(id: String(Int64.min))).identity.rpc, .integer(Int64.min))
        for id in ["true", "null", "0.0", "1e0", "1.5", "9223372036854775808", #""""#, #""x\n""#] {
            XCTAssertThrowsError(try decode(frame(id: id)), id)
        }
    }

    func testCanonicallyEquivalentIdentifiersAreByteDistinct() throws {
        let composed = try decode(frame(id: #""é""#, call: #""é""#))
        let decomposed = try decode(frame(id: #""e\u0301""#, call: #""e\u0301""#))
        XCTAssertNotEqual(composed.identity.call, decomposed.identity.call)
        XCTAssertNotEqual(composed.identity.rpc, decomposed.identity.rpc)
        XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(frame(thread: #""e\u0301""#),
            scope: scope(thread: "é"), catalog: catalog()))
        XCTAssertThrowsError(try decode(frame(thread: #""other""#)))
        XCTAssertThrowsError(try decode(frame(turn: #""other""#)))
    }

    func testFlatToolCatalogIntersectionAndNamespaceAreEnforced() throws {
        for name in NativeSubscriptionToolCatalog.readNames {
            XCTAssertEqual(try decode(frame(tool: "fusion_" + name)).nativeToolName, name)
        }
        for name in ["readFile", "foreign_readFile", "fusion_createFile", "fusion_runCommand", "exec_command"] {
            XCTAssertThrowsError(try decode(frame(tool: name)), name)
        }
        XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(frame(tool: "fusion_searchFiles"),
            scope: scope(), catalog: catalog(["readFile"])))
        for namespace in [#""""#, #""fusion""#, "{}", "true"] {
            XCTAssertThrowsError(try decode(frame(extra: ",\"namespace\":" + namespace)))
        }
        XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(frame(), scope: .claude(session: session), catalog: catalog()))
    }

    func testRawEnvelopeAndNestedArgumentsRejectDuplicatesAndUnknownFields() throws {
        let valid = String(decoding: frame(), as: UTF8.self)
        for text in [valid.replacingOccurrences(of: "{\"id\":0", with: "{\"id\":1,\"id\":0"),
                     valid.replacingOccurrences(of: "\"threadId\":\"thread\",", with: ""),
                     valid.replacingOccurrences(of: "item/tool/call", with: "item/commandExecution/requestApproval"),
                     valid.replacingOccurrences(of: "{\"id\"", with: "{\"jsonrpc\":\"1.0\",\"id\"")] {
            XCTAssertThrowsError(try decode(Data(text.utf8)))
        }
        XCTAssertNoThrow(try decode(Data(valid.replacingOccurrences(of: "{\"id\"", with: "{\"jsonrpc\":\"2.0\",\"id\"").utf8)))
        for arguments in [#"{"path":"a","p\u0061th":"b"}"#, #"{"path":"a","nested":{"x":1,"x":2}}"#, "[]", "null", "true"] {
            XCTAssertThrowsError(try decode(frame(arguments: arguments)), arguments)
        }
        XCTAssertNoThrow(try decode(frame(extra: ",\"other\":0")))
    }

    func testArgumentAndFrameByteLimitsBeforeNativeAdmission() throws {
        let limit = NativeSubscriptionToolArgumentLimits.perCallUTF8Bytes
        let prefix = #"{"path":""#; let suffix = #""}"#
        let atLimit = prefix + String(repeating: "x", count: limit - prefix.utf8.count - suffix.utf8.count) + suffix
        XCTAssertEqual(try decode(frame(arguments: atLimit)).argumentsJSON.count, limit)
        XCTAssertThrowsError(try decode(frame(arguments: "{ " + atLimit.dropFirst())))
        XCTAssertThrowsError(try decode(frame(arguments: prefix + String(repeating: "x", count: limit) + suffix)))
        XCTAssertThrowsError(try decode(Data(repeating: 32, count: 4_194_305)))
        // This decoder validates framing only. The common session still rejects
        // the deliberately overlong path before any native filesystem access.
    }

    func testObjectSlicesPreserveKeysAndNumericSourceWithoutNormalization() throws {
        let raw = #" { "é" : { "n":9007199254740993, "s":"\uD83D\uDE00" }, "e\u0301" : 1.00000000000000001 } "#
        let fields = try NativeSubscriptionStrictJSON.objectFields(Data(raw.utf8))
        XCTAssertEqual(fields.count, 2)
        XCTAssertEqual(fields[Data("é".utf8)], Data(#"{ "n":9007199254740993, "s":"\uD83D\uDE00" }"#.utf8))
        XCTAssertEqual(fields[Data("e\u{301}".utf8)], Data("1.00000000000000001".utf8))
        for text in ["[]", "true", "null", "{\"a\":1,\"a\":2}", "{} {}"] {
            XCTAssertThrowsError(try NativeSubscriptionStrictJSON.objectFields(Data(text.utf8)), text)
        }
    }
}
