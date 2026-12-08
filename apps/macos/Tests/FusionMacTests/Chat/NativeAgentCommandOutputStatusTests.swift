import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentCommandOutputStatusTests: XCTestCase {
    func testOnlyNativeReceiptSupportsTerminalCommandBadge() {
        let status = NativeAgentWorkspaceAccessStore.commandOutputStatus(resultJSON:success:)
        XCTAssertEqual(status(receipt("completed"), true), .completed)
        XCTAssertEqual(status(receipt("completed"), false), .failed)
        XCTAssertEqual(status(receipt("supervisionFailed"), false), .resultUnverified)
        XCTAssertEqual(status(receipt("supervisionFailed", cancelled: true), false), .resultUnverified)
        XCTAssertEqual(status(receipt("cancelled", cancelled: true), false), .cancelled)
        XCTAssertEqual(status(receipt("cleanupIncomplete", cleanupIncomplete: true), false), .resultUnverified)
        XCTAssertEqual(status(receipt("completed", externalEffect: "present"), true), .resultUnverified)
        XCTAssertEqual(status(receipt("cancelled", cancelled: true, externalEffect: "unknown"), false), .resultUnverified)
        XCTAssertEqual(status("Command execution ended without a receipt", false), .resultUnverified)
    }

    private func receipt(
        _ state: String,
        cancelled: Bool = false,
        cleanupIncomplete: Bool = false,
        externalEffect: String? = nil
    ) -> String {
        let effect = externalEffect.map { "\"\($0)\"" } ?? "null"
        let kind = externalEffect == nil ? "null" : "\"externalDocker\""
        return """
        {"status":"\(state)","output":"ok","message":"done","cleanupIncomplete":\(cleanupIncomplete),
         "launched":true,"cancelled":\(cancelled),"timedOut":false,"truncated":false,"exitCode":0,
         "executionKind":\(kind),"externalEffect":\(effect)}
        """
    }
}
