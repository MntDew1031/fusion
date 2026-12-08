import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeAccountRemovalTests: XCTestCase {
    func testDismissalBeforeActionPreservesExactRemovalTarget() throws {
        let account = try fixture()
        var state = NativeAccountRemovalState()
        state.request(account)
        state.isPresented = false
        XCTAssertEqual(state.confirm(), account)
        XCTAssertNil(state.confirm(), "A completed action must not repeat removal.")
        XCTAssertFalse(state.isPresented)
    }

    func testCancelClearsPendingRemovalWithoutReturningTarget() throws {
        var state = NativeAccountRemovalState()
        state.request(try fixture())
        state.cancel()
        XCTAssertNil(state.confirm())
    }

    private func fixture() throws -> NativeStoredAccount {
        let session = try NativeSession(issuer: NativeIssuer("https://fusion.example"), sessionId: UUID(),
            account: NativeAccount(ownerId: "owner-a", displayName: "Fixture", email: "fixture@example.com"),
            expiresAt: Date().addingTimeInterval(600), capabilities: NativeCapability.allCases)
        return NativeStoredAccount(session: session)
    }
}
