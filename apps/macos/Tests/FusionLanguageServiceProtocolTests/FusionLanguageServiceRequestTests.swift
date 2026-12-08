import Foundation
import XCTest
@testable import FusionLanguageServiceProtocol

final class FusionLanguageServiceRequestTests: XCTestCase {
    private let generation = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
    private let documentID = UUID(uuidString: "FEDCBA98-7654-3210-FEDC-BA9876543210")!

    func testDecodesEveryClosedMethodSchema() throws {
        let initialize = try decode(base(method: "initialize"))
        XCTAssertEqual(initialize.method, .initialize)
        XCTAssertNil(initialize.documentID)

        let shutdown = try decode(base(method: "shutdown"))
        XCTAssertEqual(shutdown.method, .shutdown)

        let open = try decode(openRequest())
        XCTAssertEqual(open.method, .open)
        XCTAssertEqual(open.documentID, documentID)
        XCTAssertEqual(open.revision, 1)
        XCTAssertEqual(open.relativePath, "Sources/Main.swift")
        XCTAssertEqual(open.text, "let answer = 42\n")

        let change = try decode(changeRequest())
        XCTAssertEqual(change.method, .change)
        XCTAssertEqual(change.documentID, documentID)
        XCTAssertEqual(change.revision, 2)
        XCTAssertEqual(change.text, "let answer = 43\n")
        XCTAssertNil(change.relativePath)

        let completion = try decode(completionRequest())
        XCTAssertEqual(completion.method, .completion)
        XCTAssertEqual(completion.offset, 17)

        let diagnostics = try decode(documentRequest(method: "diagnostics"))
        XCTAssertEqual(diagnostics.method, .diagnostics)
        XCTAssertEqual(diagnostics.documentID, documentID)

        let close = try decode(documentRequest(method: "close"))
        XCTAssertEqual(close.method, .close)
        XCTAssertEqual(close.revision, 3)

        let cancel = try decode(cancelRequest())
        XCTAssertEqual(cancel.method, .cancel)
        XCTAssertEqual(cancel.targetID, 6)
        XCTAssertNil(cancel.documentID)
    }

    func testRejectsMissingExtraneousAndNullFields() throws {
        var missing = openRequest()
        missing.removeValue(forKey: "text")
        assertRejected(missing)

        var extraneous = base(method: "initialize")
        extraneous["text"] = "unexpected"
        assertRejected(extraneous)

        var nullExtra = base(method: "shutdown")
        nullExtra["documentID"] = NSNull()
        assertRejected(nullExtra)

        var nullRequired = changeRequest()
        nullRequired["text"] = NSNull()
        assertRejected(nullRequired)
    }

    func testRejectsUnknownVersionMethodAndBooleanIntegers() throws {
        var unknownVersion = base(method: "initialize")
        unknownVersion["version"] = 2
        assertRejected(unknownVersion)

        var unknownMethod = base(method: "initialize")
        unknownMethod["method"] = "runCompiler"
        assertRejected(unknownMethod)

        var booleanVersion = base(method: "initialize")
        booleanVersion["version"] = true
        assertRejected(booleanVersion)

        var booleanID = base(method: "initialize")
        booleanID["id"] = true
        assertRejected(booleanID)

        var booleanRevision = documentRequest(method: "diagnostics")
        booleanRevision["revision"] = true
        assertRejected(booleanRevision)

        var booleanOffset = completionRequest()
        booleanOffset["offset"] = true
        assertRejected(booleanOffset)
    }

    func testRejectsNonpositiveIDsRevisionsOffsetsAndInvalidCancelTargets() throws {
        var zeroID = base(method: "initialize")
        zeroID["id"] = 0
        assertRejected(zeroID)

        var negativeID = base(method: "initialize")
        negativeID["id"] = -1
        assertRejected(negativeID)

        var zeroRevision = documentRequest(method: "close")
        zeroRevision["revision"] = 0
        assertRejected(zeroRevision)

        var negativeOffset = completionRequest()
        negativeOffset["offset"] = -1
        assertRejected(negativeOffset)

        var oversizedOffset = completionRequest()
        oversizedOffset["offset"] = FusionLanguageServiceRequest.maximumTextUTF8Bytes + 1
        assertRejected(oversizedOffset)

        var zeroTarget = cancelRequest()
        zeroTarget["targetID"] = 0
        assertRejected(zeroTarget)

        var equalTarget = cancelRequest()
        equalTarget["targetID"] = 7
        assertRejected(equalTarget)
    }

    func testTextUsesUTF8LimitsAndRejectsNUL() throws {
        let maximumText = String(
            repeating: "😀",
            count: FusionLanguageServiceRequest.maximumTextUTF8Bytes / "😀".utf8.count
        )
        var exact = changeRequest()
        exact["text"] = maximumText
        XCTAssertEqual(
            try XCTUnwrap(decode(exact).text).utf8.count,
            FusionLanguageServiceRequest.maximumTextUTF8Bytes
        )

        var oversized = changeRequest()
        oversized["text"] = maximumText + "a"
        assertRejected(oversized)

        var nul = changeRequest()
        nul["text"] = "safe\0unsafe"
        assertRejected(nul)
    }

    func testOpenRejectsUnsafeRelativePaths() throws {
        for path in [
            "",
            "/Main.swift",
            "../Main.swift",
            "Sources/../Main.swift",
            "./Main.swift",
            "Sources//Main.swift",
            "Sources\\Main.swift",
            "Sources/Main.txt",
            "Sources/\0Main.swift",
        ] {
            var request = openRequest()
            request["relativePath"] = path
            assertRejected(request, "Accepted unsafe path: \(String(reflecting: path))")
        }

        let longPath = String(repeating: "a", count: FusionLanguageServiceRequest.maximumRelativePathUTF8Bytes) + ".swift"
        var oversized = openRequest()
        oversized["relativePath"] = longPath
        assertRejected(oversized)
    }

    func testDecodeRejectsEmptyAndOversizedFramesBeforeJSON() throws {
        XCTAssertThrowsError(try FusionLanguageServiceRequest.decode(Data()))
        XCTAssertThrowsError(try FusionLanguageServiceRequest.decode(Data(
            repeating: 32,
            count: FusionLanguageServiceRequest.maximumFrameBytes + 1
        )))
    }

    private func base(method: String, id: Int = 7) -> [String: Any] {
        [
            "version": FusionLanguageServiceRequest.protocolVersion,
            "generation": generation.uuidString,
            "id": id,
            "method": method,
        ]
    }

    private func openRequest() -> [String: Any] {
        var request = base(method: "open")
        request["documentID"] = documentID.uuidString
        request["revision"] = 1
        request["relativePath"] = "Sources/Main.swift"
        request["text"] = "let answer = 42\n"
        return request
    }

    private func changeRequest() -> [String: Any] {
        var request = base(method: "change")
        request["documentID"] = documentID.uuidString
        request["revision"] = 2
        request["text"] = "let answer = 43\n"
        return request
    }

    private func completionRequest() -> [String: Any] {
        var request = base(method: "completion")
        request["documentID"] = documentID.uuidString
        request["revision"] = 3
        request["offset"] = 17
        return request
    }

    private func documentRequest(method: String) -> [String: Any] {
        var request = base(method: method)
        request["documentID"] = documentID.uuidString
        request["revision"] = 3
        return request
    }

    private func cancelRequest() -> [String: Any] {
        var request = base(method: "cancel")
        request["targetID"] = 6
        return request
    }

    private func decode(_ object: [String: Any]) throws -> FusionLanguageServiceRequest {
        try FusionLanguageServiceRequest.decode(JSONSerialization.data(withJSONObject: object))
    }

    private func assertRejected(_ object: [String: Any], _ message: String = "") {
        XCTAssertThrowsError(try decode(object), message)
    }
}
