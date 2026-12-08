import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceTransportTests:XCTestCase{
    func testFragmentedFramesAndFinalDescendantWriterRequireActualEOF()async throws{
        let box=Box()
        let script=#"import os,time; p=os.fork(); time.sleep(.15) if p==0 else None; [(os.write(1,bytes([b])),time.sleep(.0001)) for b in b'{"method":"fixture","params":{}}\n'] if p==0 else None; os._exit(0)"#
        let process=try child(script)
        let transport=NativeCodexWorkspaceTransport(process:process,limits:try limits(),receive:{box.append($0)},ended:{_ in},capture:{box.capture($0)})
        await transport.startReading()
        let start=ContinuousClock.now
        let result=try await transport.finishNaturally()
        XCTAssertGreaterThan(start.duration(to:.now),.milliseconds(100))
        XCTAssertEqual(box.frames,[Data(#"{"method":"fixture","params":{}}"#.utf8)])
        XCTAssertEqual(result.incomingBytes,box.raw.count);XCTAssertEqual(result.frames,1)
        XCTAssertEqual(process.exitObservation,.exited(0))
    }
    func testFrameOverflowPartialEOFUnexpectedResponseAndWireOverflowFailClosed()async throws{
        for script in ["import os;os.write(1,b'x'*1024)","import os;os.write(1,b'{')",
                       #"import os;os.write(1,b'{"id":99,"result":{}}\n')"#,
                       #"import os;os.write(1,b'{"method":"x","params":{}}\n'*200)"#]{
            let process=try child(script)
            let transport=NativeCodexWorkspaceTransport(process:process,limits:try limits(frame:1024,wire:2048),receive:{_ in},ended:{_ in})
            await transport.startReading()
            do{_ = try await transport.finishNaturally();XCTFail("Malformed/over-limit child accepted")}catch{}
            let drained=await transport.cancelAndDrain();XCTAssertTrue(drained);XCTAssertTrue(process.hasExited)
        }
    }
    func testPublicationTicketIsConsumedAtPhysicalWriterAndCannotReplayOrSurviveRevoke()async throws{
        for revoked in [false,true]{
            let directory=URL(fileURLWithPath:"/private/tmp/fusion-codex-write-"+UUID().uuidString)
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false);defer{try? FileManager.default.removeItem(at:directory)}
            let output=directory.appendingPathComponent("received")
            let process=try NativeCodexChildProcess(executable:URL(fileURLWithPath:"/usr/bin/python3"),
                arguments:["-c","import sys,pathlib;pathlib.Path('received').write_bytes(sys.stdin.buffer.read())"],directory:directory)
            let transport=NativeCodexWorkspaceTransport(process:process,limits:try limits(),receive:{_ in},ended:{_ in})
            await transport.startReading()
            let f=try Reply()
            if revoked{f.fence.revoke()}
            if revoked{
                do{try await transport.publish(f.reply,admission:f.admission);XCTFail("Revoked write admitted")}catch{}
                XCTAssertFalse(f.admission.wasUsed)
            }else{
                try await transport.publish(f.reply,admission:f.admission)
                do{try await transport.publish(f.reply,admission:f.admission);XCTFail("Ticket replay wrote twice")}catch{}
            }
            let metrics=try await transport.finishNaturally()
            let data=try Data(contentsOf:output)
            XCTAssertEqual(data,revoked ? Data():f.reply.bytes);XCTAssertEqual(metrics.outgoingBytes,data.count)
        }
    }
    func testCancelDrainsIdleChildAndRejectsLateWrite()async throws{
        let process=try child("import time;time.sleep(20)")
        let transport=NativeCodexWorkspaceTransport(process:process,limits:try limits(),receive:{_ in},ended:{_ in})
        await transport.startReading();transport.cancelAdmission()
        let drained=await transport.cancelAndDrain();XCTAssertTrue(drained);XCTAssertTrue(process.hasExited)
        let f=try Reply()
        do{try await transport.publish(f.reply,admission:f.admission);XCTFail("Late write after cancellation")}catch{}
        XCTAssertFalse(f.admission.wasUsed)
    }
    private func child(_ script:String)throws->NativeCodexChildProcess{
        try .init(executable:URL(fileURLWithPath:"/usr/bin/python3"),arguments:["-c",script],directory:URL(fileURLWithPath:"/private/tmp"))
    }
    private func limits(frame:Int=4096,wire:Int=16384)throws->NativeCodexWorkspaceTransport.Limits{try .init(frameBytes:frame,incomingBytes:wire,outgoingBytes:wire)}
    private final class Box:@unchecked Sendable{
        private let lock=NSLock();private var items=[Data]();private var bytes=Data()
        var frames:[Data]{lock.withLock{items}};var raw:Data{lock.withLock{bytes}}
        func append(_ value:Data){lock.withLock{items.append(value)}};func capture(_ value:Data){lock.withLock{bytes.append(value)}}
    }
    private struct Reply{
        let fence:NativeWorkspacePublicationFence
        let reply:NativeSubscriptionPreparedReply
        let admission:NativeSubscriptionPublicationAdmission
        init()throws{
            let config=try NativeWorkspaceConfiguration(grantID:UUID().uuidString.lowercased(),tools:["readFile"]);fence = .init(configuration:config)
            let call=NativeWorkspaceToolCall(callID:UUID().uuidString.lowercased(),grantID:config.grantId,toolName:"readFile",arguments:.init(path:"a"))
            let result=NativeWorkspaceToolResult(success:false,output:"Fixture unavailable",publicationFence:fence)
            let projection=try NativeSubscriptionToolProjection.make(call:call,result:result,configuration:config,expectedPublicationFence:fence,strategy:.nativeReceiptText)
            reply=try .encode(identity:.init(scope:.codex(session:UUID(),thread:try .init("t"),turn:try .init("u")),rpc:.integer(0),call:try .init("c"),message:nil,outerControl:nil),projection:projection)
            admission = .init(cancellation:.init(fence:fence,deadline:ContinuousClock.now.advanced(by:.seconds(5))))
        }
    }
}
