import Foundation
import XCTest
@testable import FusionLanguageServiceProtocol

final class FusionLanguageServiceResponseTests: XCTestCase {
    private let generation = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
    private let documentID = UUID(uuidString: "FEDCBA98-7654-3210-FEDC-BA9876543210")!

    func testDecodesAcknowledgementErrorCompletionAndDiagnostics() throws {
        let initialize = try request(baseRequest(method: "initialize", id: 1))
        let acknowledgement = try decode(baseResponse(for: initialize), for: initialize)
        XCTAssertEqual(acknowledgement.status, .ok)
        XCTAssertNil(acknowledgement.documentID)
        XCTAssertNil(acknowledgement.completions)

        let open = try request(openRequest(id: 2))
        let openAcknowledgement = try decode(baseResponse(for: open), for: open)
        XCTAssertEqual(openAcknowledgement.status, .ok)
        XCTAssertEqual(openAcknowledgement.documentID, documentID)
        XCTAssertEqual(openAcknowledgement.revision, 1)

        var errorReply = baseResponse(for: open, status: "error")
        errorReply["error"] = "invalidState"
        let error = try decode(errorReply, for: open)
        XCTAssertEqual(error.status, .error)
        XCTAssertEqual(error.error, .invalidState)
        XCTAssertEqual(error.documentID, documentID)
        XCTAssertEqual(error.revision, 1)

        let completionContext = try request(completionRequest(id: 3, offset: 5))
        let completion = try decode(completionResponse(for: completionContext), for: completionContext)
        XCTAssertEqual(completion.status, .ok)
        XCTAssertEqual(completion.truncated, false)
        let completions = try XCTUnwrap(completion.completions)
        XCTAssertEqual(completions.count, 1)
        XCTAssertEqual(completions[0].replaceOffset, 3)
        XCTAssertEqual(completions[0].placeholders, [.init(offset: 0, length: 5)])

        let diagnosticsRequest = try request(documentRequest(method: "diagnostics", id: 4))
        let diagnostics = try decode(diagnosticResponse(for: diagnosticsRequest), for: diagnosticsRequest)
        XCTAssertEqual(
            try XCTUnwrap(diagnostics.diagnostics),
            [.init(message: "Problem", severity: .warning, offset: 2, length: 1)]
        )
        XCTAssertEqual(diagnostics.truncated, false)
    }

    func testRejectsMismatchedGenerationIDAndDocumentScope() throws {
        let request = try self.request(completionRequest(id: 9, offset: 5))

        var generationMismatch = completionResponse(for: request)
        generationMismatch["generation"] = UUID().uuidString
        assertRejected(generationMismatch, for: request)

        var idMismatch = completionResponse(for: request)
        idMismatch["id"] = 10
        assertRejected(idMismatch, for: request)

        var revisionMismatch = completionResponse(for: request)
        revisionMismatch["revision"] = 99
        assertRejected(revisionMismatch, for: request)

        var missingScope = completionResponse(for: request)
        missingScope.removeValue(forKey: "documentID")
        assertRejected(missingScope, for: request)

        let initialize = try self.request(baseRequest(method: "initialize", id: 10))
        var unexpectedScope = baseResponse(for: initialize)
        unexpectedScope["documentID"] = documentID.uuidString
        unexpectedScope["revision"] = 1
        assertRejected(unexpectedScope, for: initialize)
    }

    func testRejectsMissingUnknownNullAndBooleanFields() throws {
        let request = try self.request(completionRequest(id: 11, offset: 5))

        var missing = completionResponse(for: request)
        missing.removeValue(forKey: "truncated")
        assertRejected(missing, for: request)

        var unknown = completionResponse(for: request)
        unknown["toolPath"] = "/usr/bin/swift"
        assertRejected(unknown, for: request)

        var null = completionResponse(for: request)
        null["completions"] = NSNull()
        assertRejected(null, for: request)

        var booleanID = completionResponse(for: request)
        booleanID["id"] = true
        assertRejected(booleanID, for: request)

        var booleanRange = completionResponse(for: request)
        var completion = completionValue()
        completion["replaceLength"] = true
        booleanRange["completions"] = [completion]
        assertRejected(booleanRange, for: request)

        var nestedUnknown = completionResponse(for: request)
        var unknownCompletion = completionValue()
        unknownCompletion["command"] = "swift build"
        nestedUnknown["completions"] = [unknownCompletion]
        assertRejected(nestedUnknown, for: request)

        var nestedNull = completionResponse(for: request)
        var nullCompletion = completionValue()
        nullCompletion["label"] = NSNull()
        nestedNull["completions"] = [nullCompletion]
        assertRejected(nestedNull, for: request)
    }

    func testRejectsInvalidCountsAndDiagnosticRanges() throws {
        let completionContext = try request(completionRequest(id: 12, offset: 5))
        var tooManyCompletions = completionResponse(for: completionContext)
        tooManyCompletions["completions"] = Array(repeating: completionValue(), count: 257)
        assertRejected(tooManyCompletions, for: completionContext)

        let diagnosticRequest = try request(documentRequest(method: "diagnostics", id: 13))
        var tooManyDiagnostics = diagnosticResponse(for: diagnosticRequest)
        tooManyDiagnostics["diagnostics"] = Array(repeating: diagnosticValue(), count: 513)
        assertRejected(tooManyDiagnostics, for: diagnosticRequest)

        var negativeRange = diagnosticResponse(for: diagnosticRequest)
        var negative = diagnosticValue()
        negative["offset"] = -1
        negativeRange["diagnostics"] = [negative]
        assertRejected(negativeRange, for: diagnosticRequest)

        var overflowRange = diagnosticResponse(for: diagnosticRequest)
        var overflow = diagnosticValue()
        overflow["offset"] = Int.max
        overflow["length"] = 1
        overflowRange["diagnostics"] = [overflow]
        assertRejected(overflowRange, for: diagnosticRequest)

        var outsideRange = diagnosticResponse(for: diagnosticRequest)
        var outside = diagnosticValue()
        outside["offset"] = FusionLanguageServiceRequest.maximumTextUTF8Bytes
        outside["length"] = 1
        outsideRange["diagnostics"] = [outside]
        assertRejected(outsideRange, for: diagnosticRequest)
    }

    func testRejectsRawMarkersAndInvalidPlaceholderRanges() throws {
        let request = try self.request(completionRequest(id: 14, offset: 5))

        var rawMarker = completionResponse(for: request)
        var marker = completionValue()
        marker["insertText"] = "<#value#>"
        marker["placeholders"] = []
        rawMarker["completions"] = [marker]
        assertRejected(rawMarker, for: request)

        var interiorUTF8 = completionResponse(for: request)
        var interior = completionValue()
        interior["insertText"] = "é"
        interior["placeholders"] = [["offset": 1, "length": 1]]
        interiorUTF8["completions"] = [interior]
        assertRejected(interiorUTF8, for: request)

        var overlap = completionResponse(for: request)
        var overlapping = completionValue()
        overlapping["insertText"] = "value"
        overlapping["placeholders"] = [["offset": 0, "length": 3], ["offset": 2, "length": 2]]
        overlap["completions"] = [overlapping]
        assertRejected(overlap, for: request)

        var tooManyPlaceholders = completionResponse(for: request)
        var excessive = completionValue()
        excessive["insertText"] = String(repeating: "a", count: 33)
        excessive["placeholders"] = (0..<33).map { ["offset": $0, "length": 1] }
        tooManyPlaceholders["completions"] = [excessive]
        assertRejected(tooManyPlaceholders, for: request)

        var badReplacement = completionResponse(for: request)
        var replacement = completionValue()
        replacement["replaceOffset"] = 4
        replacement["replaceLength"] = 2
        badReplacement["completions"] = [replacement]
        assertRejected(badReplacement, for: request)
    }

    func testRejectsOversizedAndNULResponseStrings() throws {
        let completionContext = try request(completionRequest(id: 15, offset: 5))
        var oversized = completionResponse(for: completionContext)
        var completion = completionValue()
        completion["label"] = String(repeating: "x", count: FusionLanguageServiceResponse.maximumStringUTF8Bytes + 1)
        oversized["completions"] = [completion]
        assertRejected(oversized, for: completionContext)

        let diagnosticsRequest = try request(documentRequest(method: "diagnostics", id: 16))
        var nul = diagnosticResponse(for: diagnosticsRequest)
        var diagnostic = diagnosticValue()
        diagnostic["message"] = "bad\0message"
        nul["diagnostics"] = [diagnostic]
        assertRejected(nul, for: diagnosticsRequest)
    }

    func testRejectsSuccessfulCancellationAndUnknownErrorCode() throws {
        let cancel = try request(cancelRequest(id: 20, targetID: 19))
        assertRejected(baseResponse(for: cancel), for: cancel)

        var unknownError = baseResponse(for: cancel, status: "error")
        unknownError["error"] = "cancelled"
        assertRejected(unknownError, for: cancel)
    }

    func testRejectsEmptyAndOversizedResponseFrames() throws {
        let request = try self.request(baseRequest(method: "initialize", id: 21))
        XCTAssertThrowsError(try FusionLanguageServiceResponse.decode(Data(), for: request))
        XCTAssertThrowsError(try FusionLanguageServiceResponse.decode(Data(
            repeating: 32,
            count: FusionLanguageServiceResponse.maximumFrameBytes + 1
        ), for: request))
    }

    private func baseRequest(method: String, id: Int) -> [String: Any] {
        [
            "version": 1,
            "generation": generation.uuidString,
            "id": id,
            "method": method,
        ]
    }

    private func openRequest(id: Int) -> [String: Any] {
        var value = documentRequest(method: "open", id: id)
        value["relativePath"] = "Sources/Main.swift"
        value["text"] = "let answer = 42\n"
        return value
    }

    private func documentRequest(method: String, id: Int) -> [String: Any] {
        var value = baseRequest(method: method, id: id)
        value["documentID"] = documentID.uuidString
        value["revision"] = 1
        return value
    }

    private func completionRequest(id: Int, offset: Int) -> [String: Any] {
        var value = documentRequest(method: "completion", id: id)
        value["offset"] = offset
        return value
    }

    private func cancelRequest(id: Int, targetID: Int) -> [String: Any] {
        var value = baseRequest(method: "cancel", id: id)
        value["targetID"] = targetID
        return value
    }

    private func baseResponse(for request: FusionLanguageServiceRequest, status: String = "ok") -> [String: Any] {
        var value: [String: Any] = [
            "version": 1,
            "generation": request.generation.uuidString,
            "id": Int(request.id),
            "status": status,
        ]
        if let documentID = request.documentID, let revision = request.revision {
            value["documentID"] = documentID.uuidString
            value["revision"] = revision
        }
        return value
    }

    private func completionResponse(for request: FusionLanguageServiceRequest) -> [String: Any] {
        var value = baseResponse(for: request)
        value["completions"] = [completionValue()]
        value["truncated"] = false
        return value
    }

    private func diagnosticResponse(for request: FusionLanguageServiceRequest) -> [String: Any] {
        var value = baseResponse(for: request)
        value["diagnostics"] = [diagnosticValue()]
        value["truncated"] = false
        return value
    }

    private func completionValue() -> [String: Any] {
        [
            "label": "value",
            "insertText": "value",
            "replaceOffset": 3,
            "replaceLength": 2,
            "placeholders": [["offset": 0, "length": 5]],
        ]
    }

    private func diagnosticValue() -> [String: Any] {
        [
            "message": "Problem",
            "severity": "warning",
            "offset": 2,
            "length": 1,
        ]
    }

    private func request(_ object: [String: Any]) throws -> FusionLanguageServiceRequest {
        try FusionLanguageServiceRequest.decode(JSONSerialization.data(withJSONObject: object))
    }

    private func decode(_ object: [String: Any], for request: FusionLanguageServiceRequest) throws -> FusionLanguageServiceResponse {
        try FusionLanguageServiceResponse.decode(JSONSerialization.data(withJSONObject: object), for: request)
    }

    private func assertRejected(_ object: [String: Any], for request: FusionLanguageServiceRequest) {
        XCTAssertThrowsError(try decode(object, for: request))
    }
}
