import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeMemoryGalaxyRuntimeTests: XCTestCase {
    func testBinaryAdapterRemovesOnlyTheEncoderDelimiterAndMeasuresPayload() throws {
        let payload = Data("{\"value\":\"line\\nline\"}\n".utf8)
        XCTAssertEqual(try NativeMemoryGalaxyRuntime.binaryPayload(payload), payload.dropLast())
        XCTAssertThrowsError(try NativeMemoryGalaxyRuntime.binaryPayload(Data("{}".utf8)))
        XCTAssertEqual(try NativeMemoryGalaxyRuntime.binaryPayload(Data(repeating: 32, count: 65_536) + Data([10])).count, 65_536)
        XCTAssertThrowsError(try NativeMemoryGalaxyRuntime.binaryPayload(Data(repeating: 32, count: 65_537) + Data([10])))
    }

    func testRawAuthenticatedServicePayloadUsesExistingMACAndSequenceVerification() throws {
        let key = Data(repeating: 7, count: 32), session = NativeRuntimeWireCodec.base64URL(Data(repeating: 8, count: 32))
        let payload = Data("{\"type\":\"memory-galaxy-ack\",\"nextIndex\":0}".utf8)
        let encoded = NativeRuntimeWireCodec.base64URL(payload)
        let mac = HMAC<SHA256>.authenticationCode(for: Data("fusion.native-runtime|3|response|\(session)|1|\(encoded)".utf8), using: SymmetricKey(data: key))
        let frame = try JSONSerialization.data(withJSONObject: ["protocol": "fusion.native-runtime", "version": 3,
            "type": "response", "sessionId": session, "sequence": 1, "payload": encoded,
            "mac": NativeRuntimeWireCodec.base64URL(Data(mac))])
        XCTAssertEqual(try NativeRuntimeWireCodec.authenticatedResponsePayload(frame, sessionKey: key, expectedSessionID: session, expectedSequence: 1), payload)
        XCTAssertThrowsError(try NativeRuntimeWireCodec.authenticatedResponsePayload(frame, sessionKey: key, expectedSessionID: session, expectedSequence: 2))
        XCTAssertThrowsError(try NativeRuntimeWireCodec.authenticatedResponsePayload(frame, sessionKey: Data(repeating: 9, count: 32), expectedSessionID: session, expectedSequence: 1))
        XCTAssertThrowsError(try NativeRuntimeWireCodec.authenticatedResponsePayload(frame, sessionKey: key, expectedSessionID: "foreign", expectedSequence: 1))
    }

    func testServiceReadyRejectsProviderCapabilityAndBooleanNumericConfusion() throws {
        var ready: [String: Any] = ["type": "ready", "requestId": "auth", "sessionId": "session",
            "capabilities": ["generate": false, "cancel": true, "tools": false, "filesystem": false, "memoryGalaxy": ["version": 2]],
            "limits": ["requestFrameBytes": 65_536, "responseFrameBytes": 262_144, "inputBytes": 134_217_728,
                "outputBytes": 67_108_864, "inputChunkBytes": 32_768, "outputChunkBytes": 98_304,
                "inputChunks": 4_096, "outputChunks": 683, "deadlineMs": 120_000]]
        try NativeMemoryGalaxyRuntime.validateReady(ready, authenticationID: "auth", sessionID: "session")
        var caps = try XCTUnwrap(ready["capabilities"] as? [String: Any])
        caps["generate"] = true; ready["capabilities"] = caps
        XCTAssertThrowsError(try NativeMemoryGalaxyRuntime.validateReady(ready, authenticationID: "auth", sessionID: "session"))
        caps["generate"] = false; caps["memoryGalaxy"] = ["version": true]; ready["capabilities"] = caps
        XCTAssertThrowsError(try NativeMemoryGalaxyRuntime.validateReady(ready, authenticationID: "auth", sessionID: "session"))
    }

    @MainActor func testQuitFreezeIsReversibleAndControlledDrainKeepsAttemptCurrent() async throws {
        let session = NativeMemoryGalaxySession(profileID: LocalProfileID(), windowID: UUID())
        let first = try XCTUnwrap(session.makeQuitPreparation())
        XCTAssertFalse(first.hasUnsavedChanges); XCTAssertTrue(first.isCurrent()); XCTAssertTrue(first.freeze())
        XCTAssertNil(session.makeQuitPreparation())
        first.cancel(); XCTAssertFalse(first.isCurrent())
        let next = try XCTUnwrap(session.makeQuitPreparation())
        XCTAssertTrue(next.freeze())
        let drained = await next.drain()
        XCTAssertTrue(drained); XCTAssertTrue(next.isCurrent())
        next.cancel()
        XCTAssertNotNil(session.makeQuitPreparation())
    }
}
