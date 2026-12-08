import Foundation
import XCTest
import FusionLanguageServiceProtocol
@testable import FusionMac

final class NativeLanguageServicePresentationTests: XCTestCase {
    private let generation = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
    private let documentID = UUID(uuidString: "FEDCBA98-7654-3210-FEDC-BA9876543210")!

    func testCompletionMapsReplacementAndInsertionPlaceholdersAcrossEmojiAndCombiningScalars() throws {
        let source = "a😀e\u{301}"
        let request = try completionRequest(id: 1, offset: source.utf8.count)
        let reply = try completionReply(
            for: request,
            completions: [[
                "label": "lambda emoji",
                "insertText": "λ😀",
                "replaceOffset": 5,
                "replaceLength": 3,
                "placeholders": [["offset": 2, "length": 4]],
            ]]
        )

        let presented = try XCTUnwrap(NativeLanguageServicePresentation.completions(reply, source: source))
        XCTAssertEqual(presented, [
            .init(
                label: "lambda emoji",
                insertText: "λ😀",
                range: NSRange(location: 3, length: 2),
                placeholders: [NSRange(location: 1, length: 2)]
            ),
        ])
    }

    func testDiagnosticsMapUTF8RangesToUTF16AndPreserveSeverity() throws {
        let source = "😀e\u{301}z"
        let request = try documentRequest(method: "diagnostics", id: 2)
        let reply = try diagnosticReply(
            for: request,
            diagnostics: [[
                "message": "combining range",
                "severity": "warning",
                "offset": 4,
                "length": 3,
            ]]
        )

        XCTAssertEqual(NativeLanguageServicePresentation.diagnostics(reply, source: source), [
            .init(
                message: "combining range",
                severity: .warning,
                range: NSRange(location: 2, length: 2)
            ),
        ])
    }

    func testValidEmptyPayloadsRemainEmptyAndNonPayloadRepliesRemainNil() throws {
        let source = "let value = 1"
        let completionRequest = try self.completionRequest(id: 3, offset: source.utf8.count)
        let emptyCompletions = try completionReply(for: completionRequest, completions: [])
        XCTAssertEqual(NativeLanguageServicePresentation.completions(emptyCompletions, source: source), [])

        let diagnosticRequest = try documentRequest(method: "diagnostics", id: 4)
        let emptyDiagnostics = try diagnosticReply(for: diagnosticRequest, diagnostics: [])
        XCTAssertEqual(NativeLanguageServicePresentation.diagnostics(emptyDiagnostics, source: source), [])

        let acknowledgementRequest = try documentRequest(method: "close", id: 5)
        let acknowledgement = try reply(baseReply(for: acknowledgementRequest), for: acknowledgementRequest)
        XCTAssertNil(NativeLanguageServicePresentation.completions(acknowledgement, source: source))
        XCTAssertNil(NativeLanguageServicePresentation.diagnostics(acknowledgement, source: source))
    }

    func testErrorReplyAndAnyMalformedSourceRangeRejectEntireReport() throws {
        let source = "😀x"
        let completionRequest = try self.completionRequest(id: 6, offset: source.utf8.count)
        let errorReply = try reply(errorReply(for: completionRequest), for: completionRequest)
        XCTAssertNil(NativeLanguageServicePresentation.completions(errorReply, source: source))

        let insideScalar = try completionReply(
            for: completionRequest,
            completions: [
                [
                    "label": "valid first",
                    "insertText": "value",
                    "replaceOffset": 4,
                    "replaceLength": 1,
                    "placeholders": [],
                ],
                [
                    "label": "bad boundary",
                    "insertText": "value",
                    "replaceOffset": 1,
                    "replaceLength": 4,
                    "placeholders": [],
                ],
            ]
        )
        XCTAssertNil(NativeLanguageServicePresentation.completions(insideScalar, source: source))

        let diagnosticRequest = try documentRequest(method: "diagnostics", id: 7)
        let outsideSource = try diagnosticReply(
            for: diagnosticRequest,
            diagnostics: [
                [
                    "message": "valid first",
                    "severity": "note",
                    "offset": 4,
                    "length": 1,
                ],
                [
                    "message": "outside source",
                    "severity": "error",
                    "offset": 8,
                    "length": 0,
                ],
            ]
        )
        XCTAssertNil(NativeLanguageServicePresentation.diagnostics(outsideSource, source: source))
    }

    func testBatchRangesPreserveMixedOrderDuplicatesAndBoundLargeUnicodeBatch() throws {
        let short = try XCTUnwrap(NativeSourceTextCoordinates("a😀e\u{301}z"))
        XCTAssertEqual(short.utf16Ranges(forUTF8Spans: [
            (offset: 5, length: 3),
            (offset: 0, length: 1),
            (offset: 1, length: 4),
            (offset: 5, length: 3),
        ]), [
            NSRange(location: 3, length: 2),
            NSRange(location: 0, length: 1),
            NSRange(location: 1, length: 2),
            NSRange(location: 3, length: 2),
        ])
        XCTAssertNil(short.utf16Ranges(forUTF8Spans: [(offset: 2, length: 0)]))
        XCTAssertNil(short.utf16Ranges(forUTF8Spans: [(offset: 2, length: Int.max - 1)]))
        XCTAssertNil(short.utf16Ranges(forUTF8Spans: Array(repeating: (offset: 0, length: 0),
                                                             count: NativeSourceTextCoordinates.maximumBatchSpans + 1)))

        let chunk = "A😀e\u{301}Z"
        let coordinates = try XCTUnwrap(NativeSourceTextCoordinates(String(repeating: chunk, count: 600)))
        var spans: [(offset: Int, length: Int)] = []
        var expected: [NSRange] = []
        for index in 0..<600 {
            let utf8Base = index * 9
            let utf16Base = index * 6
            spans.append((offset: utf8Base + 1, length: 4))
            expected.append(NSRange(location: utf16Base + 1, length: 2))
            spans.append((offset: utf8Base + 5, length: 3))
            expected.append(NSRange(location: utf16Base + 3, length: 2))
        }
        spans.reverse(); expected.reverse()
        spans.append(spans[17]); expected.append(expected[17])
        XCTAssertEqual(coordinates.utf16Ranges(forUTF8Spans: spans), expected)
    }

    func testProtocolFixtureRejectsOverflowBeforeMalformedReportCanBePresented() throws {
        let request = try completionRequest(id: 8, offset: 1)
        var object = baseReply(for: request)
        object["completions"] = [[
            "label": "overflow",
            "insertText": "v",
            "replaceOffset": Int.max,
            "replaceLength": 1,
            "placeholders": [],
        ]]
        object["truncated"] = false
        XCTAssertThrowsError(try reply(object, for: request))
    }

    private func completionRequest(id: Int, offset: Int) throws -> FusionLanguageServiceRequest {
        var object = documentRequestObject(method: "completion", id: id)
        object["offset"] = offset
        return try request(object)
    }

    private func documentRequest(method: String, id: Int) throws -> FusionLanguageServiceRequest {
        try request(documentRequestObject(method: method, id: id))
    }

    private func documentRequestObject(method: String, id: Int) -> [String: Any] {
        [
            "version": 1,
            "generation": generation.uuidString,
            "id": id,
            "method": method,
            "documentID": documentID.uuidString,
            "revision": 1,
        ]
    }

    private func baseReply(for request: FusionLanguageServiceRequest, status: String = "ok") -> [String: Any] {
        [
            "version": 1,
            "generation": request.generation.uuidString,
            "id": Int(request.id),
            "status": status,
            "documentID": documentID.uuidString,
            "revision": 1,
        ]
    }

    private func errorReply(for request: FusionLanguageServiceRequest) -> [String: Any] {
        var object = baseReply(for: request, status: "error")
        object["error"] = "sourcekitFailed"
        return object
    }

    private func completionReply(
        for request: FusionLanguageServiceRequest,
        completions: [[String: Any]]
    ) throws -> FusionLanguageServiceResponse {
        var object = baseReply(for: request)
        object["completions"] = completions
        object["truncated"] = false
        return try reply(object, for: request)
    }

    private func diagnosticReply(
        for request: FusionLanguageServiceRequest,
        diagnostics: [[String: Any]]
    ) throws -> FusionLanguageServiceResponse {
        var object = baseReply(for: request)
        object["diagnostics"] = diagnostics
        object["truncated"] = false
        return try reply(object, for: request)
    }

    private func request(_ object: [String: Any]) throws -> FusionLanguageServiceRequest {
        try FusionLanguageServiceRequest.decode(JSONSerialization.data(withJSONObject: object))
    }

    private func reply(
        _ object: [String: Any],
        for request: FusionLanguageServiceRequest
    ) throws -> FusionLanguageServiceResponse {
        try FusionLanguageServiceResponse.decode(JSONSerialization.data(withJSONObject: object), for: request)
    }
}
