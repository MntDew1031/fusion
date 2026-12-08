import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class Native74CModelTestRequiredVisualTests: XCTestCase {
    func testTestRequiredNoticeInLightAndDark() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        try await Native74CVisualEvidence.capture(
            NativeModelSettingsTestRequiredNotice(),
            labels: ["models.connection.testRequired", NativeModelSettingsTestRequiredNotice.message],
            name: "model-connection-test-required",
            size: .init(width: 620, height: 180))
    }
}
