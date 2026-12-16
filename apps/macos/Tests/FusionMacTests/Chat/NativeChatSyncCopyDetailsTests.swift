import AppKit
import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeChatSyncCopyDetailsTests: XCTestCase {
    func testCopiedPayloadOmitsChatTitlesAndPaths() throws {
        let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let reasons: [UUID: NativeChatSyncCoordinator.SkipReason] = [
            second: .hostedWireLimit, first: .unreadableLocal
        ]
        let details = NativeChatSyncDriver.copyDetails(skippedReasons: reasons, appBuild: "488")
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        NativeChatSyncAccountControl.copySyncDetails(details, to: pasteboard)
        let copied = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertEqual(copied, """
            Fusion chat sync
            App build: 488
            Skipped chats:
            00000000-0000-0000-0000-000000000001: unreadable-local
            00000000-0000-0000-0000-000000000002: hosted-wire-limit
            """)
        XCTAssertFalse(copied.contains("Secret title"))
        XCTAssertFalse(copied.contains("/Users/"))
    }

    func testLegacyReasonAndUntrustedBuildStayContentFree() {
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        XCTAssertEqual(NativeChatSyncDriver.copyDetails(skippedReasons: [id: .legacyUnknown],
                                                        appBuild: "42\n/Users/private"), """
            Fusion chat sync
            App build: unknown
            Skipped chats:
            00000000-0000-0000-0000-000000000003: legacy-unknown
            """)
    }

    func testNoNoticeHasNoCopyDetails() {
        XCTAssertNil(NativeChatSyncDriver().copyDetails)
    }
}
