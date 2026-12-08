import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeVendorExecAdmissionTests: XCTestCase {
    func testParentEOFRejectsUnrecordedChild() throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.close()
        XCTAssertFalse(NativeVendorExec.consumeParentAdmission(from: pipe.fileHandleForReading.fileDescriptor, timeoutMilliseconds: 10))
    }
    func testExactAdmissionConsumesOnlyGateByte() throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data([NativeVendorExec.parentAdmissionByte, 0x7b]))
        XCTAssertTrue(NativeVendorExec.consumeParentAdmission(from: pipe.fileHandleForReading.fileDescriptor, timeoutMilliseconds: 10))
        XCTAssertEqual(try pipe.fileHandleForReading.read(upToCount: 1), Data([0x7b]))
    }
    func testWrongByteAndNoAdmissionAreRejected() throws {
        let wrong = Pipe()
        try wrong.fileHandleForWriting.write(contentsOf: Data([0x02]))
        XCTAssertFalse(NativeVendorExec.consumeParentAdmission(from: wrong.fileHandleForReading.fileDescriptor, timeoutMilliseconds: 10))
        let waiting = Pipe()
        XCTAssertFalse(NativeVendorExec.consumeParentAdmission(from: waiting.fileHandleForReading.fileDescriptor, timeoutMilliseconds: 10))
    }
}
