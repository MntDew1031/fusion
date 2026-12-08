import Foundation
import XCTest
@testable import FusionMac

final class NativeSubscriptionToolSizingTests: XCTestCase {
    func testCatalogueOnlyIntersectsFreshReadConfiguration() throws {
        let id = UUID().uuidString.lowercased()
        let mixed = try NativeWorkspaceConfiguration(grantID:id,tools:["readFile","createFile","trashPath"])
        let catalog = try NativeSubscriptionToolCatalog(configuration:mixed)
        XCTAssertEqual(catalog.names,["readFile"])
        XCTAssertThrowsError(try catalog.validate("createFile"))
        XCTAssertThrowsError(try NativeSubscriptionToolCatalog(configuration:.init(grantID:id,tools:["createFile"])))
    }
    func testArgumentCapsAndCallBudgetHaveExplicitTSParity() throws {
        XCTAssertEqual(NativeSubscriptionToolArgumentLimits.perCallUTF8Bytes, 2_097_152)
        XCTAssertEqual(NativeSubscriptionToolArgumentLimits.perTurnUTF8Bytes, 8_388_608)
        var ledger = NativeSubscriptionToolLedger()
        for _ in 0..<4 { try ledger.admitArguments(2_097_152) }
        XCTAssertThrowsError(try ledger.admitArguments(1))
        var calls = NativeSubscriptionToolLedger()
        XCTAssertEqual(NativeWorkspaceToolLimits.maximumCalls, 96)
        for _ in 0..<NativeWorkspaceToolLimits.maximumCalls { try calls.admitArguments(1) }
        XCTAssertThrowsError(try calls.admitArguments(1))
        var oversized = NativeSubscriptionToolLedger()
        XCTAssertThrowsError(try oversized.admitArguments(2_097_153))
    }
    func testReadBudgetUsesActualDecodedBytesAndRejectsLyingReceipt() throws {
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: UUID().uuidString.lowercased(), toolName: "readFile", arguments: .init(path: "a"))
        func result(_ bytes: Int, declared: Int? = nil) throws -> NativeWorkspaceToolResult {
            let data = try JSONSerialization.data(withJSONObject: ["path":"a", "text":String(repeating:"x",count:bytes),"byteCount":declared ?? bytes,"sha256":String(repeating:"a",count:64)])
            return .init(success: true, output: String(decoding:data,as:UTF8.self))
        }
        var ledger = NativeSubscriptionToolLedger()
        for _ in 0..<4 { try ledger.admitResult(result(262_144), call: call) }
        XCTAssertThrowsError(try ledger.admitResult(result(1), call: call))
        var invalid = NativeSubscriptionToolLedger()
        XCTAssertThrowsError(try invalid.admitResult(result(10, declared: 0), call: call))
        XCTAssertThrowsError(try invalid.admitResult(.init(success:false,output:String(repeating:"x",count:4097)), call:call))
    }
    func testActualEncodedReplyAndUTF16Ceilings() throws {
        let scope = NativeSubscriptionVendorScope.codex(session:UUID(),thread:try .init("t"),turn:try .init("u"))
        let identity = NativeSubscriptionVendorCallIdentity(scope:scope,rpc:.integer(0),call:try .init("c"),message:nil,outerControl:nil)
        let configuration = try NativeWorkspaceConfiguration(grantID:UUID().uuidString.lowercased(),tools:["listDirectory"])
        let fence = NativeWorkspacePublicationFence(configuration:configuration)
        let call = NativeWorkspaceToolCall(callID:UUID().uuidString.lowercased(),grantID:configuration.grantId,toolName:"listDirectory",arguments:.init(path:"."))
        let output = String(decoding:try JSONEncoder().encode(["😀\t\"\\"]),as:UTF8.self)
        let result = NativeWorkspaceToolResult(success:true,output:output,publicationFence:fence)
        let projection = try NativeSubscriptionToolProjection.make(call:call,result:result,configuration:configuration,expectedPublicationFence:fence,strategy:.nativeReceiptText)
        let reply = try NativeSubscriptionPreparedReply.encode(identity:identity,projection:projection)
        XCTAssertEqual(reply.bytes.last,10)
        var ledger = NativeSubscriptionToolLedger()
        try ledger.admitReply(reply,projection:projection,limits:.init(frameBytes:reply.bytes.count,replyBytesPerTurn:reply.bytes.count,maximumProjectedTextUTF16Units:projection.projectedTextUTF16Units))
        XCTAssertThrowsError(try ledger.admitReply(reply,projection:projection,limits:.init(frameBytes:reply.bytes.count,replyBytesPerTurn:reply.bytes.count,maximumProjectedTextUTF16Units:projection.projectedTextUTF16Units)))
        var smaller = NativeSubscriptionToolLedger()
        XCTAssertThrowsError(try smaller.admitReply(reply,projection:projection,limits:.init(frameBytes:reply.bytes.count-1,replyBytesPerTurn:1000,maximumProjectedTextUTF16Units:100)))
        XCTAssertThrowsError(try smaller.admitReply(reply,projection:projection,limits:.init(frameBytes:1000,replyBytesPerTurn:1000,maximumProjectedTextUTF16Units:projection.projectedTextUTF16Units-1)))
        let replacement = try NativeSubscriptionToolProjection.make(call:call,result:result,configuration:configuration,expectedPublicationFence:fence,strategy:.nativeReceiptText)
        XCTAssertThrowsError(try smaller.admitReply(reply,projection:replacement,limits:.init(frameBytes:1000,replyBytesPerTurn:1000,maximumProjectedTextUTF16Units:100)))
    }
}
