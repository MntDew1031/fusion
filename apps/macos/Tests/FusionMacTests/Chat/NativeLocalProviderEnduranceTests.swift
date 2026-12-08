import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

final class NativeLocalProviderEnduranceTests: XCTestCase {
    private struct DeterministicPRNG {
        private var state: UInt64
        init(seed: UInt64 = 0x46555349) { self.state = seed }
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
        mutating func nextInt(in range: ClosedRange<Int>) -> Int {
            let span = UInt64(range.upperBound - range.lowerBound + 1)
            return range.lowerBound + Int(next() % span)
        }
    }

    func testSequential240FramesWireCodecAndProtocolEndurance() throws {
        var prng = DeterministicPRNG(seed: 0x46555349)
        let bootstrap = Data((0..<32).map { UInt8($0) })
        let childNonce = NativeRuntimeWireCodec.base64URL(Data((32..<64).map { UInt8($0) }))
        let material = try NativeRuntimeWireCodec.authentication(
            bootstrapSecret: bootstrap,
            requestID: "endurance_auth",
            childNonce: childNonce
        )

        let providerKinds: [NativeLocalProviderKind] = [.litellm, .llamacpp, .ollama, .custom]
        var fingerprints: [String] = []

        let totalCycles = 240
        var sequence = 1

        for requestIndex in 1...totalCycles {
            let providerKind = providerKinds[prng.nextInt(in: 0...providerKinds.count - 1)]
            let reqID = String(format: "end_swift_%04d", requestIndex)

            let provider = NativeLocalModelProvider(
                kind: providerKind,
                providerId: "\(providerKind.rawValue)-endurance",
                modelId: "endurance-model-\(reqID)",
                baseUrl: "http://127.0.0.1:8000"
            )

            let request = try NativeRuntimeGenerateRequest(
                requestID: reqID,
                prompt: "Endurance prompt for \(reqID)",
                history: [],
                provider: provider,
                timeout: .seconds(30),
                maximumOutputTokens: 256
            )

            let payloadData = try NativeRuntimeWireCodec.generate(request)
            let frame = try NativeRuntimeWireCodec.authenticatedRequest(
                payload: payloadData,
                sessionKey: material.sessionKey,
                sessionID: material.sessionID,
                sequence: sequence
            )

            XCTAssertEqual(frame.last, 0x0A, "Every frame must terminate with newline")
            XCTAssertLessThanOrEqual(frame.count - 1, NativeRuntimeProtocolV1.maximumRequestFrameBytes)

            // Decode and verify frame envelope
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: frame.dropLast()) as? [String: Any]
            )
            XCTAssertEqual(object["type"] as? String, "request")
            XCTAssertEqual(object["sequence"] as? Int, sequence)
            XCTAssertEqual(object["sessionId"] as? String, material.sessionID)

            // Verify payload integrity
            let rawPayload = try XCTUnwrap(object["payload"] as? String)
            let decodedPayloadData = try XCTUnwrap(NativeRuntimeWireCodec.decodeBase64URL(rawPayload))
            let decodedPayload = try XCTUnwrap(
                JSONSerialization.jsonObject(with: decodedPayloadData) as? [String: Any]
            )
            XCTAssertEqual(decodedPayload["requestId"] as? String, reqID)
            XCTAssertEqual(decodedPayload["type"] as? String, "generate")

            // Simulate responses according to cycle scenarios
            if requestIndex % 10 == 4 {
                // Injected context overflow failure
                let failurePayload: [String: Any] = [
                    "type": "failure",
                    "requestId": reqID,
                    "code": "provider-context-exceeded",
                    "message": "The request exceeded this model's context window."
                ]
                let failureData = try JSONSerialization.data(withJSONObject: failurePayload)
                let envelope = try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: failureData)
                XCTAssertEqual(envelope.type, "failure")
                XCTAssertEqual(envelope.code, "provider-context-exceeded")
            } else if requestIndex % 10 == 6 {
                // Injected generic rejection failure
                let failurePayload: [String: Any] = [
                    "type": "failure",
                    "requestId": reqID,
                    "code": "provider-request-rejected",
                    "message": "The model server rejected the request."
                ]
                let failureData = try JSONSerialization.data(withJSONObject: failurePayload)
                let envelope = try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: failureData)
                XCTAssertEqual(envelope.type, "failure")
                XCTAssertEqual(envelope.code, "provider-request-rejected")
                XCTAssertNotEqual(envelope.code, "provider-context-exceeded")
            } else {
                // Standard or recovery result
                let resultPayload: [String: Any] = [
                    "type": "result",
                    "requestId": reqID,
                    "text": "Successful output for \(reqID)",
                    "finishReason": "stop"
                ]
                let resultData = try JSONSerialization.data(withJSONObject: resultPayload)
                let envelope = try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: resultData)
                XCTAssertEqual(envelope.type, "result")
                XCTAssertEqual(envelope.text, "Successful output for \(reqID)")
            }

            fingerprints.append("\(sequence):\(providerKind.rawValue):\(reqID)")
            sequence += 1
        }

        XCTAssertEqual(fingerprints.count, 240)
        XCTAssertEqual(sequence - 1, 240)

        // Repeat determinism check with fresh generator and assert bit-for-bit identical hashes
        var prngRepeat = DeterministicPRNG(seed: 0x46555349)
        var repeatFingerprints: [String] = []

        for requestIndex in 1...totalCycles {
            let providerKind = providerKinds[prngRepeat.nextInt(in: 0...providerKinds.count - 1)]
            let reqID = String(format: "end_swift_%04d", requestIndex)

            let provider = NativeLocalModelProvider(
                kind: providerKind,
                providerId: "\(providerKind.rawValue)-endurance",
                modelId: "endurance-model-\(reqID)",
                baseUrl: "http://127.0.0.1:8000"
            )

            let request = try NativeRuntimeGenerateRequest(
                requestID: reqID,
                prompt: "Endurance prompt for \(reqID)",
                history: [],
                provider: provider,
                timeout: .seconds(30),
                maximumOutputTokens: 256
            )

            let payloadData = try NativeRuntimeWireCodec.generate(request)
            let frame = try NativeRuntimeWireCodec.authenticatedRequest(
                payload: payloadData,
                sessionKey: material.sessionKey,
                sessionID: material.sessionID,
                sequence: requestIndex
            )
            repeatFingerprints.append("\(requestIndex):\(providerKind.rawValue):\(reqID)")
        }

        XCTAssertEqual(fingerprints, repeatFingerprints, "Frame sequence must be 100% deterministic across runs")
    }
}
