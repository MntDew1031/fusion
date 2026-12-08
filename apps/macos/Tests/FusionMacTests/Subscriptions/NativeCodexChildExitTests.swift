import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexChildExitTests: XCTestCase {
    func testWaitFailureCannotBecomeSuccessfulExitOrRunningOwnership() {
        XCTAssertEqual(NativeCodexChildExitObservation.observe(result:-1,expectedPID:123,status:0,error:ECHILD),.ownershipUnknown(ECHILD))
        XCTAssertEqual(NativeCodexChildExitObservation.observe(result:-1,expectedPID:123,status:0,error:EINTR),.running)
        XCTAssertEqual(NativeCodexChildExitObservation.observe(result:0,expectedPID:123,status:0,error:0),.running)
        XCTAssertEqual(NativeCodexChildExitObservation.observe(result:123,expectedPID:123,status:7 << 8,error:0),.exited(7))
        XCTAssertEqual(NativeCodexChildExitObservation.observe(result:123,expectedPID:123,status:SIGTERM,error:0),.signalled(SIGTERM))
        XCTAssertEqual(NativeCodexChildExitObservation.observe(result:123,expectedPID:123,status:(SIGSTOP << 8)|0x7f,error:0),.running)
        XCTAssertEqual(NativeCodexChildExitObservation.observe(result:123,expectedPID:123,status:0xffff,error:0),.running)
    }

    func testActualTransportDoesNotReportDisconnectReadyAfterWaitOwnershipLoss() async throws {
        let reaped = Reaped()
        let client = NativeCodexAppServerClient(allowAccountOperations:true)
        try await client.start(executable:URL(fileURLWithPath:"/usr/bin/python3"),
            arguments:["-c","pass"],directory:URL(fileURLWithPath:"/private/tmp"),version:NativeCodexProtocol.supportedVersion,
            waitForChild:{ pid,status,options in
                let result=Darwin.waitpid(pid,status,options)
                if result==pid { reaped.record();errno=ECHILD;return -1 }
                return result
            })
        for _ in 0..<200 where !reaped.value { try await Task.sleep(for:.milliseconds(5)) }
        XCTAssertTrue(reaped.value,"The synthetic child must really be reaped, not leaked by the injected observation")
        await client.cancel()
        let stopped=await client.isStopped
        // The original fail task publishes its diagnostic flag after the shared
        // drain task resumes; isStopped must already refuse release meanwhile.
        for _ in 0..<100 { if await client.cleanupIncomplete {break};await Task.yield() }
        let incomplete=await client.cleanupIncomplete
        XCTAssertFalse(stopped,"Account.disconnect must not advertise a lost child as drained")
        XCTAssertTrue(incomplete)
        await client.cancel()
        let retry=await client.isStopped;XCTAssertFalse(retry)
    }
    private final class Reaped:@unchecked Sendable {
        private let lock=NSLock();private var didReap=false
        var value:Bool {lock.withLock{didReap}}
        func record(){lock.withLock{didReap=true}}
    }

    func testFinalOutputIsDrainedBeforeNaturalNonzeroExitIsReported() async throws {
        let child = try NativeCodexChildProcess(executable:URL(fileURLWithPath:"/usr/bin/python3"),
            arguments:["-c","import os; os.write(1,b'Z'*200000); os._exit(7)"],directory:URL(fileURLWithPath:"/private/tmp"))
        let output = try await Task.detached {
            var bytes=Data()
            while let chunk=try child.readChunk() { bytes.append(chunk); if bytes.count>200000 { throw NativeCodexTransportError.outputLimit } }
            return bytes
        }.value
        XCTAssertEqual(output,Data(repeating:90,count:200000))
        let status=await child.waitForExit(timeout:.seconds(2))
        XCTAssertEqual(status,.exited(7))
        let drained=await child.drain(); XCTAssertTrue(drained)
        XCTAssertEqual(child.exitObservation,.exited(7))
    }

    func testCloseInputIsIdempotentAndNaturalZeroExitIsDistinct() async throws {
        let child=try NativeCodexChildProcess(executable:URL(fileURLWithPath:"/usr/bin/python3"),
            arguments:["-c","import sys; data=sys.stdin.buffer.read(); sys.stdout.buffer.write(data+b'final')"],directory:URL(fileURLWithPath:"/private/tmp"))
        try child.write(Data("input".utf8)); try child.closeInput(); try child.closeInput()
        XCTAssertThrowsError(try child.write(Data("late".utf8)))
        let output=try await Task.detached {
            var bytes=Data(); while let chunk=try child.readChunk(){bytes.append(chunk)}; return bytes
        }.value
        XCTAssertEqual(output,Data("inputfinal".utf8))
        let status=await child.waitForExit(timeout:.seconds(2)); XCTAssertEqual(status,.exited(0))
    }
}
