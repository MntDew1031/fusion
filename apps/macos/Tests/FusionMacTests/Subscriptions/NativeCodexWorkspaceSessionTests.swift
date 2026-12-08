import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceSessionTests:XCTestCase {
    func testModerationMetadataCannotCreateAuthorityOrTerminalState()throws{
        var h=try Fixture()
        let metadata=try h.frame("turn/moderationMetadata",["metadata":["tool":"fusion_readFile","approved":true]])
        XCTAssertThrowsError(try h.session.receive(metadata))
        _ = try h.session.receive(h.frame("turn/started",["turn":["id":"turn","status":"inProgress"]]))
        for _ in 0..<2{XCTAssertNil(try h.session.receive(metadata))}
        XCTAssertEqual(h.session.callCount,0);XCTAssertEqual(h.session.text,"");XCTAssertFalse(h.session.terminal)
        XCTAssertThrowsError(try h.session.receive(h.frame("turn/completed",["turn":["id":"turn","itemsView":"summary","status":"completed","items":[]]])))
        let completed:[String:Any]=["type":"agentMessage","id":"agent","text":"323"]
        try h.event("item/started",item:["type":"agentMessage","id":"agent","text":""])
        XCTAssertEqual(try h.session.receive(h.frame("item/agentMessage/delta",["itemId":"agent","delta":"323"])),"323")
        try h.event("item/completed",item:completed)
        XCTAssertNil(try h.session.receive(metadata))
        _ = try h.session.receive(h.frame("turn/completed",["turn":["id":"turn","itemsView":"summary","status":"completed","items":[completed]]]))
        XCTAssertTrue(h.session.terminal);XCTAssertThrowsError(try h.session.receive(metadata))
    }

    func testSummaryTerminalOmitsVerifiedToolWithOrWithoutCompaction()throws{
        for compact in [false,true]{
            var h=try Fixture();try h.startAndPublish()
            try h.event("item/completed",item:h.toolCompleted())
            if compact {try h.event("item/started",item:["type":"contextCompaction","id":"compact"]);try h.event("item/completed",item:["type":"contextCompaction","id":"compact"])}
            let agent:[String:Any] = ["type":"agentMessage","id":"agent","text":""]
            try h.event("item/started",item:agent)
            let delta=try h.session.receive(h.frame("item/agentMessage/delta",["itemId":"agent","delta":"done"]))
            XCTAssertEqual(delta,"done")
            let completed:[String:Any] = ["type":"agentMessage","id":"agent","text":"done"]
            try h.event("item/completed",item:completed)
            _ = try h.session.receive(h.frame("turn/completed",["turn":["id":"turn","itemsView":"summary","status":"completed","items":[completed]]]))
            XCTAssertTrue(h.session.terminal);XCTAssertEqual(h.session.compactions,compact ? 1:0)
            XCTAssertThrowsError(try h.session.reserve(h.call))
        }
    }
    func testOpaqueTerminalSummariesCannotAddNativeCallsOrReplaceTheAnswer() throws {
        for summary in ["future", ["opaque": true], [["type":"dynamicToolCall","id":"never-admitted","success":true]]] as [Any] {
            var h=try Fixture();try h.startAndPublish()
            try h.event("item/completed",item:h.toolCompleted())
            try h.event("item/started",item:["type":"agentMessage","id":"agent","text":""])
            _ = try h.session.receive(h.frame("item/agentMessage/delta",["itemId":"agent","delta":"native answer"]))
            try h.event("item/completed",item:["type":"agentMessage","id":"agent","text":"different metadata"])
            _ = try h.session.receive(h.frame("turn/completed",["turn":["id":"turn","status":"completed","items":summary]]))
            XCTAssertTrue(h.session.terminal);XCTAssertEqual(h.session.callCount,1)
            XCTAssertEqual(h.session.text,"native answer")
        }
    }
    func testMirrorMustBeExactAndPhysicallyAdmitted()throws{
        for kind in ["unwritten","text","success","arguments","foreign"]{
            var h=try Fixture();try h.startAndPublish(write:kind != "unwritten")
            var item=h.toolCompleted()
            if kind=="text"{item["contentItems"]=[["type":"inputText","text":"altered"]]}
            if kind=="success"{item["success"]=NSNumber(value:1)}
            if kind=="arguments"{item["arguments"]=["path":"other"]}
            if kind=="foreign"{item["id"]="other"}
            if kind=="extraItem"{item["futureGrant"]=true}
            if kind=="extraReceipt"{item["contentItems"]=[["type":"inputText","text":String(decoding:h.reply.projection.sourceReceiptUTF8,as:UTF8.self),"futureGrant":true]]}
            XCTAssertThrowsError(try h.event("item/completed",item:item),kind)
        }
    }
    func testNativeMirrorIgnoresExtraMetadataAfterPhysicalPublication() throws {
        var h=try Fixture();try h.startAndPublish()
        var item=h.toolCompleted();item["futureMetadata"]=true
        item["contentItems"]=[["type":"inputText","text":String(decoding:h.reply.projection.sourceReceiptUTF8,as:UTF8.self),"futureMetadata":true]]
        XCTAssertNoThrow(try h.event("item/completed",item:item))
    }
    func testReplayForeignIdentityBuiltinAndIncompleteTerminalFailClosed()throws{
        var h=try Fixture();try h.startAndPublish()
        XCTAssertThrowsError(try h.session.reserve(h.call))
        XCTAssertThrowsError(try h.event("item/started",item:["type":"commandExecution","id":"builtin"]))
        XCTAssertThrowsError(try h.session.receive(h.frame("turn/completed",["turn":["id":"turn","itemsView":"summary","status":"completed","items":[]]])))
        var frame=try XCTUnwrap(JSONSerialization.jsonObject(with:h.call) as? [String:Any])
        var params=try XCTUnwrap(frame["params"] as? [String:Any]);params["turnId"]="foreign";frame["params"]=params
        XCTAssertThrowsError(try h.session.reserve(JSONSerialization.data(withJSONObject:frame)))
    }
    func testPreAckQueueReservesExactIDsBeforeReplayAndBoundsFrames()throws{
        var ingress=NativeCodexWorkspaceIngress(maximumCalls:4)
        let h=try Fixture()
        try ingress.reserve(h.call);try ingress.buffer(h.call)
        XCTAssertEqual(ingress.takePending(),[h.call])
        XCTAssertThrowsError(try ingress.reserve(h.call),"Taking pre-ack frames must not reset replay reservations")
        var canonical=NativeCodexWorkspaceIngress(maximumCalls:4)
        for (id,call) in [("é","é"),("e\u{301}","e\u{301}")]{
            try canonical.reserve(JSONSerialization.data(withJSONObject:["id":id,"method":"item/tool/call","params":["callId":call]]))
        }
        var bounded=NativeCodexWorkspaceIngress(maximumCalls:1)
        for _ in 0..<64{try bounded.buffer(Data("{}".utf8))}
        XCTAssertThrowsError(try bounded.buffer(Data("{}".utf8)))
        var bytes=NativeCodexWorkspaceIngress(maximumCalls:1)
        try bytes.buffer(Data(repeating:32,count:4_194_304));XCTAssertThrowsError(try bytes.buffer(Data([32])))
    }
    private struct Fixture{
        var session:NativeCodexWorkspaceSession
        let call:Data
        let reply:NativeSubscriptionPreparedReply
        let admission:NativeSubscriptionPublicationAdmission
        init()throws{
            let config=try NativeWorkspaceConfiguration(grantID:UUID().uuidString.lowercased(),tools:["readFile"])
            let fence=NativeWorkspacePublicationFence(configuration:config)
            let scope=NativeSubscriptionVendorScope.codex(session:UUID(),thread:try .init("thread"),turn:try .init("turn"))
            let catalog=try NativeSubscriptionToolCatalog(configuration:config)
            session=try .init(scope:scope,catalog:catalog,maximumCalls:4)
            call=try JSONSerialization.data(withJSONObject:["id":0,"method":"item/tool/call","params":["threadId":"thread","turnId":"turn","callId":"call","tool":"fusion_readFile","arguments":["path":"a"]]])
            let vendor=try NativeCodexWorkspaceCall.decode(call,scope:scope,catalog:catalog)
            let text="é😀";let sha=SHA256.hash(data:Data(text.utf8)).map{String(format:"%02x",$0)}.joined()
            let receipt=try JSONSerialization.data(withJSONObject:["path":"a","text":text,"byteCount":text.utf8.count,"sha256":sha])
            let native=NativeWorkspaceToolCall(callID:UUID().uuidString.lowercased(),grantID:config.grantId,toolName:"readFile",arguments:.init(path:"a"))
            let result=NativeWorkspaceToolResult(success:true,output:String(decoding:receipt,as:UTF8.self),publicationFence:fence)
            let projection=try NativeSubscriptionToolProjection.make(call:native,result:result,configuration:config,expectedPublicationFence:fence,strategy:.nativeReceiptText)
            reply=try .encode(identity:vendor.identity,projection:projection)
            admission = .init(cancellation:.init(fence:fence,deadline:ContinuousClock.now.advanced(by:.seconds(10))))
        }
        mutating func startAndPublish(write:Bool=true)throws{
            _ = try session.receive(frame("turn/started",["turn":["id":"turn","status":"inProgress"]]))
            try event("item/started",item:["type":"dynamicToolCall","id":"call","tool":"fusion_readFile","namespace":NSNull(),"arguments":["path":"a"],"status":"inProgress","contentItems":NSNull(),"success":NSNull()])
            _ = try session.reserve(call);try session.prepared(reply);try session.publishing(reply,admission)
            if write{try admission.perform{}}
        }
        func toolCompleted()->[String:Any]{["type":"dynamicToolCall","id":"call","tool":"fusion_readFile","namespace":NSNull(),"arguments":["path":"a"],"status":"completed","success":true,"durationMs":0,"contentItems":[["type":"inputText","text":String(decoding:reply.projection.sourceReceiptUTF8,as:UTF8.self)]]]}
        mutating func event(_ method:String,item:[String:Any])throws{_ = try session.receive(frame(method,["item":item]))}
        func frame(_ method:String,_ fields:[String:Any])throws->Data{
            var params=fields;params["threadId"]="thread";params["turnId"]="turn"
            return try JSONSerialization.data(withJSONObject:["method":method,"params":params])
        }
    }
}
