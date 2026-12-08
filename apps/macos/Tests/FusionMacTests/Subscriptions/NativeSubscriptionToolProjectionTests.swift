import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

final class NativeSubscriptionToolProjectionTests: XCTestCase {
    func testRealHostWholeFilesProjectWithoutChangingNativeReceiptBudgets() async throws {
        let directory = URL(fileURLWithPath:"/private/tmp/fusion-projection-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:directory) }
        let host = try NativeAgentWorkspaceHost(rootURL:directory)
        let configuration = try NativeWorkspaceConfiguration(grantID:host.grantID,tools:["readFile"])
        let binding = try NativeWorkspaceRunBinding(configuration:configuration) { call,_ in await host.execute(call) }
        for text in ["", "\"\\\t\u{1}😀é", String(repeating:"\u{1}",count:262144)] {
            try Data(text.utf8).write(to:directory.appendingPathComponent("a.txt"))
            let call = NativeWorkspaceToolCall(callID:UUID().uuidString.lowercased(),grantID:host.grantID,toolName:"readFile",arguments:.init(path:"a.txt"))
            let result = await binding.handler(call,.unmanaged)
            XCTAssertTrue(result.success)
            let projection = try NativeSubscriptionToolProjection.make(call:call,result:result,configuration:configuration,expectedPublicationFence:binding.publicationFence,strategy:.claudeWholeFileBlocks)
            XCTAssertEqual(projection.form,.claudeWholeFileBlocks)
            XCTAssertEqual(projection.sourceReceiptUTF8,Data(result.output.utf8))
            XCTAssertEqual(projection.sourceReceiptSHA256,Data(SHA256.hash(data:Data(result.output.utf8))))
            XCTAssertEqual(Data(projection.textBlocks[1].utf8),Data(text.utf8))
            let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(projection.textBlocks[0].utf8)) as? [String:Any])
            XCTAssertEqual(Set(metadata.keys),["path","byteCount","sha256"])
            XCTAssertEqual(metadata["byteCount"] as? Int,text.utf8.count)
            XCTAssertEqual(metadata["sha256"] as? String,Self.hash(text))
            let reply = try NativeSubscriptionPreparedReply.encode(identity:Self.claudeID(),projection:projection)
            let blocks = try Self.claudeBlocks(reply)
            XCTAssertEqual(blocks.map { Data($0.utf8) },projection.textBlocks.map { Data($0.utf8) })
            var ledger = NativeSubscriptionToolLedger()
            try ledger.admitResult(result,call:call)
            try ledger.admitReply(reply,projection:projection,limits:.init(frameBytes:4_194_304,replyBytesPerTurn:4_194_304,maximumProjectedTextUTF16Units:500000))
            XCTAssertEqual(ledger.resultBytes,result.output.utf8.count)
            XCTAssertEqual(ledger.readBytes,text.utf8.count)
            if text.utf8.count == 262144 {
                XCTAssertGreaterThan(result.output.utf16.count,1_500_000)
                XCTAssertLessThan(projection.projectedTextUTF16Units,500000)
                XCTAssertGreaterThan(reply.bytes.count,1_500_000)
            }
        }
    }

    func testMalformedOrForeignReceiptCannotMintProjection() throws {
        let f = try Source()
        var invalid = [[String:Any]]()
        for (key,value) in [("path","other" as Any),("byteCount",0 as Any),("sha256",String(repeating:"a",count:64) as Any),("text",NSNull() as Any),("extra",true as Any)] {
            var object = f.object; object[key] = value; invalid.append(object)
        }
        for object in invalid {
            let result = NativeWorkspaceToolResult(success:true,output:String(decoding:try JSONSerialization.data(withJSONObject:object),as:UTF8.self),publicationFence:f.fence)
            XCTAssertThrowsError(try f.project(result))
        }
        let duplicate = NativeWorkspaceToolResult(success:true,output:#"{"path":"a","path":"b","text":"x","byteCount":1,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}"#,publicationFence:f.fence)
        XCTAssertThrowsError(try f.project(duplicate))
        let other = NativeWorkspacePublicationFence(configuration:f.configuration)
        XCTAssertThrowsError(try f.project(.init(success:true,output:f.result.output,publicationFence:other)))
        let foreignConfig = try NativeWorkspaceConfiguration(grantID:UUID().uuidString.lowercased(),tools:["readFile"])
        XCTAssertThrowsError(try NativeSubscriptionToolProjection.make(call:f.call,result:f.result,configuration:foreignConfig,expectedPublicationFence:f.fence,strategy:.claudeWholeFileBlocks))
        f.fence.revoke(); XCTAssertThrowsError(try f.project(f.result))
    }

    func testCanonicalEquivalentPathMismatchAndSourceSubstitutionReject() throws {
        let f = try Source(path:"é")
        var wrong = f.object; wrong["path"] = "e\u{301}"
        let result = NativeWorkspaceToolResult(success:true,output:String(decoding:try JSONSerialization.data(withJSONObject:wrong),as:UTF8.self),publicationFence:f.fence)
        XCTAssertThrowsError(try f.project(result))
        let projection = try f.project(f.result)
        let otherCall = NativeWorkspaceToolCall(callID:UUID().uuidString.lowercased(),grantID:f.call.grantID,toolName:f.call.toolName,arguments:f.call.arguments)
        XCTAssertThrowsError(try projection.validateSource(call:otherCall,result:f.result,expectedPublicationFence:f.fence))
        XCTAssertThrowsError(try projection.validateSource(call:f.call,result:.init(success:false,output:f.result.output,publicationFence:f.fence),expectedPublicationFence:f.fence))
        XCTAssertThrowsError(try projection.validateSource(call:f.call,result:.init(success:true,output:f.result.output+" ",publicationFence:f.fence),expectedPublicationFence:f.fence))
    }

    func testTypedEncodersPreserveIDsFlagsAndRefuseCodexTwoBlockAssumption() throws {
        let f = try Source()
        let two = try f.project(f.result)
        let codex = NativeSubscriptionVendorCallIdentity(scope:.codex(session:UUID(),thread:try .init("t"),turn:try .init("u")),rpc:.integer(0),call:try .init("c"),message:nil,outerControl:nil)
        XCTAssertThrowsError(try NativeSubscriptionPreparedReply.encode(identity:codex,projection:two))
        let one = try NativeSubscriptionToolProjection.make(call:f.call,result:f.result,configuration:f.configuration,expectedPublicationFence:f.fence,strategy:.nativeReceiptText)
        let reply = try NativeSubscriptionPreparedReply.encode(identity:codex,projection:one)
        try NativeSubscriptionStrictJSON.validate(reply.bytes)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with:reply.bytes) as? [String:Any])
        XCTAssertEqual(Set(object.keys),["id","result"]); XCTAssertEqual(object["id"] as? Int,0)
        let result = try XCTUnwrap(object["result"] as? [String:Any]); XCTAssertEqual(result["success"] as? Bool,true)
        let content = try XCTUnwrap(result["contentItems"] as? [[String:Any]])
        XCTAssertEqual(Data(try XCTUnwrap(content.first?["text"] as? String).utf8),one.sourceReceiptUTF8)
        let failure = NativeWorkspaceToolResult(success:false,output:"Unavailable",publicationFence:f.fence)
        let denied = try f.project(failure)
        XCTAssertEqual(denied.form,.nativeReceiptText); XCTAssertFalse(denied.nativeSuccess)
        let claude = try NativeSubscriptionPreparedReply.encode(identity:Self.claudeID(),projection:denied)
        let outer = try XCTUnwrap(JSONSerialization.jsonObject(with:claude.bytes) as? [String:Any])
        let response = try XCTUnwrap(outer["response"] as? [String:Any])
        XCTAssertEqual(Data(try XCTUnwrap(response["request_id"] as? String).utf8),Data("e\u{301}".utf8))
        let payload = try XCTUnwrap(response["response"] as? [String:Any]); let mcp = try XCTUnwrap(payload["mcp_response"] as? [String:Any])
        XCTAssertEqual(mcp["id"] as? String,"0")
        XCTAssertEqual((mcp["result"] as? [String:Any])?["isError"] as? Bool,true)
    }

    private static func hash(_ text:String)->String { SHA256.hash(data:Data(text.utf8)).map { String(format:"%02x",$0) }.joined() }
    private static func claudeID() throws -> NativeSubscriptionVendorCallIdentity {
        .init(scope:.claude(session:UUID()),rpc:.string(try .init("0")),call:try .init("tool"),message:try .init("message"),outerControl:try .init("e\u{301}"))
    }
    private static func claudeBlocks(_ reply:NativeSubscriptionPreparedReply) throws -> [String] {
        try NativeSubscriptionStrictJSON.validate(reply.bytes)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with:reply.bytes) as? [String:Any])
        let response = try XCTUnwrap(object["response"] as? [String:Any]); let payload = try XCTUnwrap(response["response"] as? [String:Any])
        let mcp = try XCTUnwrap(payload["mcp_response"] as? [String:Any]); let result = try XCTUnwrap(mcp["result"] as? [String:Any])
        return try XCTUnwrap(result["content"] as? [[String:String]]).map { try XCTUnwrap($0["text"]) }
    }
    private struct Source {
        let configuration:NativeWorkspaceConfiguration
        let fence:NativeWorkspacePublicationFence
        let call:NativeWorkspaceToolCall
        let object:[String:Any]
        let result:NativeWorkspaceToolResult
        init(path:String="a") throws {
            configuration = try .init(grantID:UUID().uuidString.lowercased(),tools:["readFile"])
            fence = .init(configuration:configuration)
            call = .init(callID:UUID().uuidString.lowercased(),grantID:configuration.grantId,toolName:"readFile",arguments:.init(path:path))
            object = ["path":path,"text":"😀x","byteCount":5,"sha256":NativeSubscriptionToolProjectionTests.hash("😀x")]
            result = .init(success:true,output:String(decoding:try JSONSerialization.data(withJSONObject:object),as:UTF8.self),publicationFence:fence)
        }
        func project(_ result:NativeWorkspaceToolResult) throws -> NativeSubscriptionToolProjection {
            try .make(call:call,result:result,configuration:configuration,expectedPublicationFence:fence,strategy:.claudeWholeFileBlocks)
        }
    }
}
