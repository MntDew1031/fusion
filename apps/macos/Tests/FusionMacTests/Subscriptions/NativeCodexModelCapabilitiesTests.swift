import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexModelCapabilitiesTests: XCTestCase {
    func testReportedEffortsRemainOpaqueAndUnknownDiffersFromEmpty() throws {
        let unknown = try XCTUnwrap(NativeCodexModel.parse(Self.page([Self.row("unknown")])).first)
        XCTAssertNil(unknown.reasoningEfforts); XCTAssertNil(unknown.defaultReasoningEffort)
        var empty = Self.row("empty"); empty["supportedReasoningEfforts"] = []
        XCTAssertEqual(try NativeCodexModel.parse(Self.page([empty])).first?.reasoningEfforts, [])
        var reported = Self.row("reported")
        reported["supportedReasoningEfforts"] = [["reasoningEffort": "vendor-custom", "description": "Vendor description"]]
        reported["defaultReasoningEffort"] = "vendor-custom"; reported["hidden"] = true; reported["isDefault"] = true
        let model = try XCTUnwrap(NativeCodexModel.parse(Self.page([reported])).first)
        XCTAssertEqual(model.reasoningEfforts, [.init(effort: "vendor-custom", description: "Vendor description")])
        XCTAssertEqual(model.defaultReasoningEffort, "vendor-custom"); XCTAssertTrue(model.isHidden); XCTAssertTrue(model.isDefault)
        XCTAssertFalse(unknown.isDefault)
        XCTAssertTrue(model.supports(reasoningEffort: "vendor-custom")); XCTAssertFalse(model.supports(reasoningEffort: "high"))
        XCTAssertFalse(unknown.supports(reasoningEffort: "high"))
    }

    func testReasoningMembershipAndEqualityAreByteExact() throws {
        let composed = "\u{e9}", decomposed = "e\u{301}"
        XCTAssertEqual(composed, decomposed)
        let model = NativeCodexModel(id: "a", displayName: "A", reasoningEfforts: [.init(effort: composed, description: "")])
        XCTAssertTrue(model.supports(reasoningEffort: composed))
        XCTAssertFalse(model.supports(reasoningEffort: decomposed))
        XCTAssertNotEqual(NativeModelReasoningEffort(effort: composed, description: ""), .init(effort: decomposed, description: ""))
    }

    func testCanonicallyEquivalentModelIDsAreRefusedWithinOnePage() throws {
        let composed = "\u{e9}", decomposed = "e\u{301}"
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(Data(composed.utf8), Data(decomposed.utf8))
        XCTAssertThrowsError(try NativeCodexModel.parse(Self.page([Self.row(composed), Self.row(decomposed)]))) { error in
            XCTAssertEqual(error as? NativeCodexTransportError, .malformedFrame)
        }
    }

    func testCanonicallyEquivalentModelIDsAreRefusedAcrossPages() async throws {
        let fixture = CatalogPages([
            try Self.page([Self.row("\u{e9}")], cursor: "next"),
            try Self.page([Self.row("e\u{301}")])
        ])
        do {
            _ = try await NativeCodexModel.loadCatalog { try await fixture.next($0) }
            XCTFail("Ambiguous model aliases must reject the entire catalog")
        } catch { XCTAssertEqual(error as? NativeCodexTransportError, .malformedFrame) }
        let cursors = await fixture.cursors
        XCTAssertEqual(cursors, [nil, "next"])
    }

    func testMalformedCapabilityMetadataIsRefusedRatherThanDowngradedToUnknown() throws {
        let bad: [[String: Any]] = [
            ["supportedReasoningEfforts": NSNull()], ["supportedReasoningEfforts": "high"],
            ["supportedReasoningEfforts": [["reasoningEffort": "high"]]],
            ["supportedReasoningEfforts": [["reasoningEffort": "", "description": ""]]],
            ["supportedReasoningEfforts": [["reasoningEffort": "high\n", "description": ""]]],
            ["supportedReasoningEfforts": [["reasoningEffort": "high", "description": String(repeating: "a", count: 1025)]]],
            ["supportedReasoningEfforts": Array(repeating: ["reasoningEffort": "high", "description": ""], count: 2)],
            ["supportedReasoningEfforts": (0..<33).map { ["reasoningEffort": "e\($0)", "description": ""] }],
            ["defaultReasoningEffort": NSNull()], ["defaultReasoningEffort": String(repeating: "a", count: 129)],
            ["supportedReasoningEfforts": [["reasoningEffort": "low", "description": ""]], "defaultReasoningEffort": "high"],
            ["hidden": 1], ["hidden": "false"], ["isDefault": 1], ["isDefault": "true"]
        ]
        for fields in bad {
            var row = Self.row("a"); row.merge(fields) { _, new in new }
            XCTAssertThrowsError(try NativeCodexModel.parse(Self.page([row])))
            row["inputModalities"] = ["image"]
            XCTAssertThrowsError(try NativeCodexModel.parse(Self.page([row])), "Non-text rows must not bypass metadata validation")
        }
        XCTAssertThrowsError(try NativeCodexModel.parse(Data(#"{"data":[],"data":[]}"#.utf8)))
    }

    func testCatalogRequestIncludesHiddenAndExactCursorAndTurnUsesOnlyChosenEffort() throws {
        let request = try Self.params(.models(cursor: "opaque-page-2"))
        XCTAssertEqual(request["limit"] as? Int, 100)
        XCTAssertEqual(request["includeHidden"] as? Bool, true)
        XCTAssertEqual(request["cursor"] as? String, "opaque-page-2")
        XCTAssertNil(try Self.params(.models())["cursor"])
        XCTAssertEqual(try Self.params(.textTurn(threadID: "thread", prompt: "prompt", reasoningEffort: "custom"))["effort"] as? String, "custom")
        XCTAssertNil(try Self.params(.textTurn(threadID: "thread", prompt: "prompt"))["effort"])
        XCTAssertNil(try Self.params(.textThread(model: "model"))["effort"])
        for invalid in ["", "bad\n", "bad\u{202e}", String(repeating: "x", count: 129)] {
            XCTAssertThrowsError(try Self.params(.textTurn(threadID: "thread", prompt: "prompt", reasoningEffort: invalid)))
        }
        for invalid in ["", "bad\n", String(repeating: "x", count: 1025)] {
            XCTAssertThrowsError(try Self.params(.models(cursor: invalid)))
        }
    }

    func testPaginationLoadsAllTenPagesAndPreservesOrder() async throws {
        let pages = try (0..<10).map { page in
            try Self.page((0..<100).map { Self.row("\(page)-\($0)") }, cursor: page == 9 ? nil : "\(page + 1)")
        }
        let fixture = CatalogPages(pages)
        let models = try await NativeCodexModel.loadCatalog { try await fixture.next($0) }
        XCTAssertEqual(models.count, 1000); XCTAssertEqual(models.first?.id, "0-0"); XCTAssertEqual(models.last?.id, "9-99")
        let cursors = await fixture.cursors
        XCTAssertEqual(cursors, [nil] + (1..<10).map { Optional(String($0)) })
    }

    func testPaginationRejectsLateMalformedDuplicateAndRepeatedCursorWithoutPartialResult() async throws {
        var nonText = Self.row("a"); nonText["inputModalities"] = ["image"]
        let scenarios = [
            [try Self.page([Self.row("a")], cursor: "next"), Data(#"{"data":[{}]}"#.utf8)],
            [try Self.page([nonText], cursor: "next"), try Self.page([Self.row("a")])],
            [try Self.page([Self.row("a")], cursor: "next"), try Self.page([Self.row("b")], cursor: "next")],
            try (0..<10).map { try Self.page([Self.row("\($0)")], cursor: "\($0 + 1)") }
        ]
        for pages in scenarios {
            let fixture = CatalogPages(pages)
            do { _ = try await NativeCodexModel.loadCatalog { try await fixture.next($0) }; XCTFail("No partial result is valid") }
            catch { XCTAssertTrue(error is NativeCodexTransportError || error is NativeCodexModelCatalogError) }
            let count = await fixture.cursors.count
            XCTAssertLessThanOrEqual(count, 10)
        }
        for cursor in ["" as Any, 7, "bad\n"] {
            XCTAssertThrowsError(try NativeCodexModel.parsePage(JSONSerialization.data(withJSONObject: ["data": [], "nextCursor": cursor])))
        }
    }

    func testCancellationAfterFirstPageDoesNotFetchNextPage() async throws {
        let fixture = CatalogPages([try Self.page([Self.row("a")], cursor: "next")])
        let task = Task {
            try await NativeCodexModel.loadCatalog { cursor in
                let page = try await fixture.next(cursor)
                withUnsafeCurrentTask { $0?.cancel() }
                return page
            }
        }
        do { _ = try await task.value; XCTFail("Cancelled catalog cannot publish") }
        catch { XCTAssertTrue(error is CancellationError) }
        let count = await fixture.cursors.count; XCTAssertEqual(count, 1)
    }

    private static func row(_ id: String) -> [String: Any] { ["id": id, "model": id, "displayName": id] }
    private static func page(_ rows: [[String: Any]], cursor: String? = nil) throws -> Data {
        var object: [String: Any] = ["data": rows]
        if let cursor { object["nextCursor"] = cursor }
        return try JSONSerialization.data(withJSONObject: object)
    }
    private static func params(_ request: NativeCodexProtocol.Request) throws -> [String: Any] {
        let envelope = try request.envelope(id: 1)
        let object = try JSONSerialization.jsonObject(with: envelope)
        let frame = try XCTUnwrap(object as? [String: Any])
        return try XCTUnwrap(frame["params"] as? [String: Any])
    }
}

private actor CatalogPages {
    let pages: [Data]
    var cursors: [String?] = []
    init(_ pages: [Data]) { self.pages = pages }
    func next(_ cursor: String?) throws -> Data {
        guard cursors.count < pages.count else { throw NativeCodexTransportError.unexpectedResponse }
        let page = pages[cursors.count]; cursors.append(cursor); return page
    }
}
