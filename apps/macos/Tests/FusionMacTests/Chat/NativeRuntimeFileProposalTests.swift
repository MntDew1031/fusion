import Foundation
import XCTest
@testable import FusionMac

final class NativeRuntimeFileProposalTests: XCTestCase {
    private let contextID = "12345678-1234-1234-1234-123456789abc"

    func testExplicitContextAndProposalPreserveExactTextAndRejectModeDrift() throws {
        let text = "\u{FEFF}é\r\ne\u{301}\n"
        let context = try NativeRuntimeFileAssistance(contextID: contextID, mode: .replace, displayName: "file.swift", text: text)
        let request = try NativeRuntimeGenerateRequest(prompt: "Propose an edit", provider: .developerDefault, fileAssistance: context)
        let encoded = try NativeRuntimeWireCodec.generate(request)
        struct Wire: Decodable { let fileAssistance: NativeRuntimeFileAssistance }
        let wire = try JSONDecoder().decode(Wire.self, from: encoded)
        XCTAssertEqual(Array(try XCTUnwrap(wire.fileAssistance.text).utf8), Array(text.utf8))
        XCTAssertTrue(String(decoding: encoded, as: UTF8.self).contains("\u{FEFF}"))
        let proposal = try NativeRuntimeFileProposal(contextID: contextID, mode: .replace, text: text)
        XCTAssertTrue(proposal.matches(context))
        XCTAssertFalse(proposal.matches(try NativeRuntimeFileAssistance(contextID: contextID, mode: .create)))
        XCTAssertThrowsError(try NativeRuntimeFileAssistance(contextID: contextID, mode: .create, text: ""))
        XCTAssertThrowsError(try NativeRuntimeFileProposal(contextID: contextID, mode: .replace, text: "", suggestedName: "forged.swift"))
        XCTAssertThrowsError(try NativeRuntimeFileProposal(contextID: contextID, mode: .create, text: ""))
    }

    func testUTF8BoundsFilenameAndStrictDecodedKeys() throws {
        XCTAssertNoThrow(try NativeRuntimeFileProposal(contextID: contextID, mode: .replace, text: String(repeating: "é", count: 8192)))
        XCTAssertThrowsError(try NativeRuntimeFileProposal(contextID: contextID, mode: .replace, text: String(repeating: "é", count: 8193)))
        for name in ["", ".", "..", "folder/file", "folder\\file", "hidden\u{202E}.swift", String(repeating: "é", count: 128)] {
            XCTAssertThrowsError(try NativeRuntimeFileProposal(contextID: contextID, mode: .create, text: "", suggestedName: name))
        }
        let base: [String: Any] = ["version": 1, "contextId": contextID, "mode": "replace", "text": ""]
        for changed in [base.merging(["grant": "forged"]) { _, new in new },
                        base.merging(["text": NSNull()]) { _, new in new },
                        base.merging(["version": 2]) { _, new in new },
                        base.merging(["contextId": contextID.uppercased()]) { _, new in new }] {
            XCTAssertThrowsError(try JSONDecoder().decode(NativeRuntimeFileProposal.self, from: JSONSerialization.data(withJSONObject: changed)))
        }
        XCTAssertThrowsError(try JSONDecoder().decode(NativeRuntimeFileProposal.self,
            from: Data("{\"version\":1,\"contextId\":\"\(contextID)\",\"mode\":\"replace\",\"text\":\"\\ud800\"}".utf8)))
    }

    func testRequestPreflightsEncodedFrameBeforeAdmissionAndUsesUTF16Counts() throws {
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: String(repeating: "🪐", count: 16_385), provider: .developerDefault))
        let context = try NativeRuntimeFileAssistance(contextID: contextID, mode: .replace, displayName: "file.swift", text: String(repeating: "\u{1}", count: 16384))
        XCTAssertThrowsError(try NativeRuntimeWireCodec.preflight(NativeRuntimeGenerateRequest(prompt: "edit", provider: .developerDefault, fileAssistance: context))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .frameTooLarge)
        }
        let request = try NativeRuntimeGenerateRequest(prompt: "edit", provider: .developerDefault,
            fileAssistance: NativeRuntimeFileAssistance(contextID: contextID, mode: .create))
        XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(request))
    }

    func testSharedTypeScriptGoldenFramesAuthenticateAndDecode() throws {
        let source = URL(fileURLWithPath: #filePath)
        let root = source.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("Runtime/Tests/Fixtures/native-file-assistance-v3.json")
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let key = Data(repeating: 0x41, count: 32)
        let sessionID = try XCTUnwrap(fixture["sessionId"] as? String)
        for row in try XCTUnwrap(fixture["responses"] as? [[String: Any]]) {
            let serialized = try XCTUnwrap(row["serialized"] as? String)
            let decoded = try NativeRuntimeWireCodec.decodeAuthenticatedResponse(Data(serialized.utf8), sessionKey: key, expectedSessionID: sessionID, expectedSequence: 1)
            if decoded.type == "ready" { XCTAssertTrue(try XCTUnwrap(decoded.capabilities).isAllowed) }
            if decoded.type == "result" {
                let proposal = try XCTUnwrap(decoded.proposal)
                let expected = proposal.mode == .create ? "" : "\u{FEFF}after\r\n"
                XCTAssertEqual(Array(proposal.text.utf8), Array(expected.utf8))
            }
        }
        for row in try XCTUnwrap(fixture["requests"] as? [[String: Any]]) {
            let frame = try XCTUnwrap(row["frame"] as? [String: Any])
            let payload = try XCTUnwrap(NativeRuntimeWireCodec.decodeBase64URL(try XCTUnwrap(frame["payload"] as? String)))
            let payloadObject = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            guard payloadObject["type"] as? String == "generate", payloadObject["fileAssistance"] != nil else {
                continue
            }
            struct Wire: Decodable {
                let requestId: String; let prompt: String; let history: [NativeChatHistoryMessage]
                let provider: NativeLocalModelProvider; let fileAssistance: NativeRuntimeFileAssistance
            }
            let wire = try JSONDecoder().decode(Wire.self, from: payload)
            let request = try NativeRuntimeGenerateRequest(requestID: wire.requestId, prompt: wire.prompt,
                history: wire.history, provider: wire.provider, fileAssistance: wire.fileAssistance)
            let roundTrip = try JSONDecoder().decode(Wire.self, from: NativeRuntimeWireCodec.generate(request))
            XCTAssertEqual(roundTrip.fileAssistance, wire.fileAssistance)
            XCTAssertEqual(Array((roundTrip.fileAssistance.text ?? "").utf8), Array((wire.fileAssistance.text ?? "").utf8))
            let actual = try NativeRuntimeWireCodec.authenticatedRequest(payload: payload, sessionKey: key, sessionID: sessionID, sequence: 1)
            let actualObject = try XCTUnwrap(JSONSerialization.jsonObject(with: actual) as? [String: Any])
            XCTAssertEqual(actualObject["mac"] as? String, frame["mac"] as? String)
            XCTAssertEqual(actual.count - 1, row["frameByteCount"] as? Int)
        }
    }
}
