import Foundation
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class NativeBrowserTransferReviewTests: XCTestCase {
    func test74EApproveForMeAutoChecksOnlyExactCurrentDownload() async {
        let store = NativeBrowserTransferReviewStore()
        let request = BrowserTransferRequest(kind: .download, sourceURL: URL(string: "https://example.com/file")!,
            suggestedFilename: "file.txt", sessionID: UUID(), documentID: UUID(), runID: UUID(),
            agentRequestID: UUID(), expiresAt: Date().addingTimeInterval(60))
        let allowed = await store.request(request, approvalMode: .approveForMe, isCurrent: { true })
        XCTAssertTrue(allowed)
        XCTAssertNil(store.pending)
        let stale = await store.request(request, approvalMode: .approveForMe, isCurrent: { false })
        XCTAssertFalse(stale)
    }

    func test74EApproveForMeUploadStillNeedsExactDecision() async throws {
        let store = NativeBrowserTransferReviewStore()
        let request = BrowserTransferRequest(kind: .upload, sourceURL: URL(string: "https://example.com/form")!,
            suggestedFilename: "chosen.txt", sessionID: UUID(), documentID: UUID(), runID: UUID(),
            agentRequestID: UUID(), expiresAt: Date().addingTimeInterval(60))
        let shown = expectation(description: "upload review shown")
        withObservationTracking({ _ = store.pending }, onChange: { shown.fulfill() })
        let result = Task { await store.request(request, approvalMode: .approveForMe, isCurrent: { true }) }
        await fulfillment(of: [shown], timeout: 2)
        XCTAssertEqual(store.pending, request)
        store.resolve(id: request.id, approved: false)
        let denied = await result.value
        XCTAssertFalse(denied)
    }

    func testBrowser300ReviewUsesRemainingAbsoluteDeadlineAfterNinetySeconds() async throws {
        let started = Date(timeIntervalSince1970: 1_000)
        var now = started.addingTimeInterval(90)
        var remaining: Duration?
        let sleeping = expectation(description: "absolute deadline scheduled")
        let store = NativeBrowserTransferReviewStore(now: { now }, sleep: { duration in
            remaining = duration
            sleeping.fulfill()
            try await Task.sleep(for: .seconds(600))
        })
        let request = BrowserTransferRequest(kind: .download,
            sourceURL: URL(string: "http://127.0.0.1/file")!, suggestedFilename: "fixture.txt",
            sessionID: UUID(), documentID: UUID(), runID: UUID(), agentRequestID: UUID(),
            expiresAt: started.addingTimeInterval(600))
        let result = Task { await store.request(request) { true } }
        await fulfillment(of: [sleeping], timeout: 2)
        XCTAssertEqual(remaining, .seconds(510))
        store.resolve(id: request.id, approved: true)
        let allowed = await result.value
        XCTAssertTrue(allowed)
        now = started.addingTimeInterval(600)
        let expired = await store.request(request) { true }
        XCTAssertFalse(expired, "Re-presenting an exact request cannot renew its overall deadline")
        XCTAssertNil(store.pending)
    }

    func testTransferWaitsForExplicitDecisionAndRejectsChangedOwner() async throws {
        let store = NativeBrowserTransferReviewStore()
        let request = fixture()
        var current = true
        let shown = expectation(description: "review shown")
        withObservationTracking({ _ = store.pending }, onChange: { shown.fulfill() })
        let result = Task { await store.request(request) { current } }
        await fulfillment(of: [shown], timeout: 2)
        XCTAssertEqual(store.pending, request)
        current = false
        store.resolve(id: request.id, approved: true)
        let allowed = await result.value
        XCTAssertFalse(allowed)
        XCTAssertNil(store.pending)
    }

    func testCancelledReviewNeverApprovesAReplacementRequest() async throws {
        let store = NativeBrowserTransferReviewStore()
        let first = fixture()
        let firstShown = expectation(description: "first review shown")
        withObservationTracking({ _ = store.pending }, onChange: { firstShown.fulfill() })
        let firstResult = Task { await store.request(first) { true } }
        await fulfillment(of: [firstShown], timeout: 2)
        store.cancel()
        let firstAllowed = await firstResult.value
        XCTAssertFalse(firstAllowed)

        let second = fixture()
        let secondShown = expectation(description: "second review shown")
        withObservationTracking({ _ = store.pending }, onChange: { secondShown.fulfill() })
        let secondResult = Task { await store.request(second) { true } }
        await fulfillment(of: [secondShown], timeout: 2)
        store.resolve(id: first.id, approved: true)
        XCTAssertEqual(store.pending, second)
        store.resolve(id: second.id, approved: false)
        let secondAllowed = await secondResult.value
        XCTAssertFalse(secondAllowed)
    }

    func testTaskCancellationDeniesPendingTransfer() async throws {
        let store = NativeBrowserTransferReviewStore()
        let request = fixture()
        let shown = expectation(description: "review shown")
        withObservationTracking({ _ = store.pending }, onChange: { shown.fulfill() })
        let result = Task { await store.request(request) { true } }
        await fulfillment(of: [shown], timeout: 2)
        result.cancel()
        let settled = expectation(description: "cancelled review settles")
        Task {
            let allowed = await result.value
            XCTAssertFalse(allowed)
            settled.fulfill()
        }
        await fulfillment(of: [settled], timeout: 2)
        store.cancel()
        XCTAssertNil(store.pending)
    }

    private func fixture() -> BrowserTransferRequest {
        BrowserTransferRequest(kind: .download, sourceURL: URL(string: "http://127.0.0.1:8765/harmless.txt")!,
            suggestedFilename: "harmless.txt", sessionID: UUID(), documentID: UUID(), runID: UUID(), agentRequestID: UUID(), expiresAt: Date().addingTimeInterval(600))
    }
}
