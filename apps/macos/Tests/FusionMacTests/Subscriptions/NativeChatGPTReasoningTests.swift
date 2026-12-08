import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTReasoningTests: XCTestCase {
    func testReportedOptionsAndDefaultPreserveExactValuesWithoutInventingCapabilities() throws {
        let options: [[String: Any]] = [
            ["effort": "high", "description": "More reasoning"],
            ["effort": "future-mode", "description": ""]
        ]
        let model = try parse(["supported_reasoning_levels": options, "default_reasoning_level": "future-mode"])
        XCTAssertEqual(model.reasoningEfforts?.map(\.effort), ["high", "future-mode"])
        XCTAssertEqual(model.reasoningEfforts?.map(\.description), ["More reasoning", ""])
        XCTAssertEqual(model.defaultReasoningEffort, "future-mode")
        XCTAssertTrue(model.supports(reasoningEffort: "high"))
        XCTAssertFalse(model.supports(reasoningEffort: "low"))
    }

    func testMissingEmptyNullDefaultAndDefaultOnlyStayDistinct() throws {
        let missing = try parse([:])
        XCTAssertNil(missing.reasoningEfforts)
        XCTAssertNil(missing.defaultReasoningEffort)
        let empty = try parse(["supported_reasoning_levels": []])
        XCTAssertEqual(empty.reasoningEfforts, [])
        XCTAssertNil(empty.defaultReasoningEffort)
        let nullDefault = try parse(["default_reasoning_level": NSNull()])
        XCTAssertNil(nullDefault.reasoningEfforts)
        XCTAssertNil(nullDefault.defaultReasoningEffort)
        let defaultOnly = try parse(["default_reasoning_level": "high"])
        XCTAssertEqual(defaultOnly.defaultReasoningEffort, "high")
        XCTAssertNil(defaultOnly.reasoningEfforts)
        for model in [missing, empty, nullDefault, defaultOnly] {
            XCTAssertFalse(model.supports(reasoningEffort: "high"))
        }
        XCTAssertThrowsError(try parse(["supported_reasoning_levels": NSNull()])) {
            XCTAssertEqual($0 as? NativeChatGPTCatalogFailure, .row)
        }
    }

    func testMalformedAndContradictoryCapabilitiesRejectEvenHiddenRows() throws {
        let high: [String: Any] = ["effort": "high", "description": "Synthetic"]
        let malformed: [[String: Any]] = [
            ["supported_reasoning_levels": true],
            ["supported_reasoning_levels": ["high"]],
            ["supported_reasoning_levels": [["effort": "high"]]],
            ["supported_reasoning_levels": [["effort": "", "description": ""]]],
            ["supported_reasoning_levels": [["effort": "high", "description": true]]],
            ["supported_reasoning_levels": [["effort": "high", "description": "line\nbreak"]]],
            ["supported_reasoning_levels": [["effort": "high", "description": String(repeating: "a", count: 1025)]]],
            ["supported_reasoning_levels": [high, high]],
            ["supported_reasoning_levels": (0..<33).map { ["effort": "effort-\($0)", "description": ""] }],
            ["supported_reasoning_levels": [], "default_reasoning_level": "high"],
            ["supported_reasoning_levels": [high], "default_reasoning_level": "low"],
            ["default_reasoning_level": true],
            ["default_reasoning_level": "high\u{200b}"]
        ]
        for fields in malformed {
            for visibility in ["list", "hide"] {
                XCTAssertThrowsError(try parse(fields, visibility: visibility)) {
                    XCTAssertEqual($0 as? NativeChatGPTCatalogFailure, .row)
                }
            }
        }
    }

    func testReasoningDefaultMembershipUsesExactUTF8() throws {
        let composed = "caf\u{e9}", decomposed = "cafe\u{301}"
        let option = ["effort": composed, "description": "Synthetic"]
        XCTAssertThrowsError(try parse(["supported_reasoning_levels": [option],
                                       "default_reasoning_level": decomposed]))
        let model = try parse(["supported_reasoning_levels": [option,
            ["effort": decomposed, "description": "Distinct bytes"]], "default_reasoning_level": decomposed])
        XCTAssertEqual(model.reasoningEfforts?.count, 2)
        XCTAssertEqual(Data(try XCTUnwrap(model.defaultReasoningEffort).utf8), Data(decomposed.utf8))
    }

    func testFreshAccountCapabilityRemovalRefusesBeforeCredentialAndChildHandoff() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        let catalog = ChatGPTReasoningCatalogTransport()
        let persistence = SessionPersistence(), clock = fixture.clock
        let session = NativeChatGPTAccountSession(fixtureClient: fixture.client,
            catalog: NativeChatGPTCatalogClient(transport: catalog),
            persist: { try persistence.save($0) }, now: { clock.now() })
        _ = try await session.begin(fixture.attempt())
        _ = try await session.complete(callback: fixture.callback())
        let account = NativeChatGPTCodexAccount(session: session, checkOwnership: {}, retireOwner: {
            do { try await session.retire(); return .settled }
            catch { return .ownershipUnknown }
        }, makeLaunch: { _, _, _ in
            XCTFail("Removed capability must not hand off a credential")
            throw NativeCodexTransportError.invalidRequest
        }, makeText: { _, _ in
            XCTFail("Removed capability must not create a child")
            throw NativeCodexTransportError.invalidRequest
        })
        addTeardownBlock { _ = await account.disconnectState() }
        try await account.prepare()
        let original = try await account.models()
        XCTAssertTrue(try XCTUnwrap(original.first).supports(reasoningEffort: "high"))
        await catalog.removeHigh()
        let run = try await account.preparedTextEvents(model: "same", reasoningEffort: "high",
            transcript: "Synthetic capability removal", timeout: .seconds(5), admission: .init())
        do {
            for try await _ in run.events { XCTFail("Removed capability must not publish events") }
            XCTFail("Removed capability completed")
        } catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
        let settlement = await run.waitForSettlement()
        XCTAssertEqual(settlement, .settled)
        let requests = await catalog.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.url == NativeChatGPTCatalogClient.endpoint })
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") },
                       ["Bearer synthetic-access", "Bearer synthetic-access"])
        XCTAssertEqual(persistence.writes, 1)
        let state = await session.state
        XCTAssertEqual(state, .ready)
    }

    private func parse(_ fields: [String: Any], visibility: String = "list") throws -> NativeCodexModel {
        var row: [String: Any] = ["slug": "same", "display_name": "Synthetic", "visibility": visibility]
        row.merge(fields) { _, new in new }
        let models = try NativeChatGPTCatalogClient.parse(JSONSerialization.data(withJSONObject: ["models": [row]]))
        return try XCTUnwrap(models.first)
    }
}

private actor ChatGPTReasoningCatalogTransport: NativeHTTPTransport {
    private var hasHigh = true
    private(set) var requests: [URLRequest] = []
    func removeHigh() { hasHigh = false }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request)
        let options = (hasHigh ? ["low", "high"] : ["low"]).map { ["effort": $0, "description": "Synthetic"] }
        let data = try JSONSerialization.data(withJSONObject: ["models": [["slug": "same",
            "display_name": "Synthetic", "visibility": "list", "supported_reasoning_levels": options]]])
        return NativeHTTPResult(statusCode: 200, url: NativeChatGPTCatalogClient.endpoint,
                                mimeType: "application/json", data: data)
    }
}
