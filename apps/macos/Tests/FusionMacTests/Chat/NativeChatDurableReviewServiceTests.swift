import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatDurableReviewServiceTests: XCTestCase {
    func testCurrentSchemaReviewDecisionPersistsWithoutInventingEffectOrAuthority() async throws {
        let fixture = try ChatTransferFolderFixture()
        var settled = false
        defer { if settled && (testRun?.failureCount ?? 1) == 0 { fixture.remove() } }
        let library = fixture.service()
        await library.load()
        let sibling = try await library.createThread()
        let thread = try await library.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: "review-\(UUID().uuidString)")
        try library.reserveRun(owner)
        _ = try await library.beginExecution(prompt: "Synthetic review only", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: owner)
        let call = NativeWorkspaceToolCall(callID: "review-call", grantID: UUID().uuidString.lowercased(),
            toolName: "createFile", arguments: .init(path: "fixture.txt", text: "synthetic"))
        let bridge = NativeChatToolHistoryCapture.bridge(library: library, owner: owner)
        try await bridge.begin(call)
        let reviewBridge = try XCTUnwrap(bridge.review)
        let review = try await reviewBridge.prepare(call, request(profile: fixture.owner))
        let pending = try XCTUnwrap(library.thread(id: thread.id)?.toolHistory?.records.first)
        XCTAssertEqual(pending.review, review)
        XCTAssertEqual(review.binding.threadID, thread.id)
        XCTAssertEqual(review.binding.paneID, owner.paneID)
        XCTAssertNil(pending.outcome)
        XCTAssertEqual(pending.delivery, .pending)
        let diskPending = try await fixture.persistedThread(thread.id)
        XCTAssertEqual(diskPending.toolHistory?.records.first?.review, review)
        try await reviewBridge.decide(review, .acceptedForThisAttempt)
        let accepted = try XCTUnwrap(library.thread(id: thread.id)?.toolHistory?.records.first)
        XCTAssertEqual(accepted.review?.disposition, .acceptedForThisAttempt)
        XCTAssertNil(accepted.outcome, "A persisted decision is not evidence that a file was created")
        do { try await reviewBridge.decide(review, .acceptedForThisAttempt); XCTFail("Replayed approval accepted") }
        catch { XCTAssertEqual(error as? NativeRuntimeError, NativeChatToolHistoryCapture.storageFailure) }
        _ = try await library.completeExecution(text: "Synthetic response without dispatch", finishReason: "stop", usage: nil, owner: owner)
        library.releaseRun(owner)
        XCTAssertEqual(library.thread(id: sibling.id), sibling)
        let before = try fixture.rootBytes()
        settled = await library.drain()
        XCTAssertTrue(settled)
        let persisted = try await fixture.persistedThread(thread.id)
        XCTAssertEqual(persisted.toolHistory?.records.first, accepted)
        let reopened = fixture.service()
        await reopened.load()
        XCTAssertEqual(reopened.thread(id: thread.id)?.toolHistory?.records.first, accepted)
        XCTAssertEqual(reopened.thread(id: sibling.id), sibling)
        XCTAssertEqual(try fixture.rootBytes(), before)
        XCTAssertTrue(reopened.threads.flatMap(\.executions).allSatisfy { $0.status != .running })
        do { try await reviewBridge.decide(review, .declined); XCTFail("Old owner regained approval authority") }
        catch { XCTAssertEqual(error as? NativeRuntimeError, NativeChatToolHistoryCapture.storageFailure) }
        let reopenedSettled = await reopened.drain()
        XCTAssertTrue(reopenedSettled)
    }

    func testForeignProjectProfileAndLateReviewCannotBePublished() async throws {
        let fixture = try ChatTransferFolderFixture()
        var settled = false
        defer { if settled && (testRun?.failureCount ?? 1) == 0 { fixture.remove() } }
        let library = fixture.service()
        await library.load()
        let thread = try await library.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: "foreign-\(UUID().uuidString)")
        try library.reserveRun(owner)
        _ = try await library.beginExecution(prompt: "Synthetic foreign refusal", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: owner)
        let call = NativeWorkspaceToolCall(callID: "review-call", grantID: UUID().uuidString.lowercased(),
            toolName: "createFile", arguments: .init(path: "fixture.txt", text: "synthetic"))
        _ = try await library.beginToolCall(owner: owner, callID: call.callID,
            toolName: call.toolName, relativePath: call.arguments.path)
        let before = try fixture.rootBytes()
        do { _ = try await library.prepareToolReview(owner: owner, call: call, request: request(profile: LocalProfileID()))
            XCTFail("Foreign project profile admitted")
        } catch { XCTAssertEqual(error as? NativeChatLibraryServiceError, .staleSelection) }
        XCTAssertEqual(try fixture.rootBytes(), before)
        _ = try await library.completeExecution(text: "No dispatch", finishReason: "stop", usage: nil, owner: owner)
        library.releaseRun(owner)
        do { _ = try await library.prepareToolReview(owner: owner, call: call, request: request(profile: fixture.owner))
            XCTFail("Terminal execution gained a review")
        } catch { XCTAssertEqual(error as? NativeChatLibraryServiceError, .staleSelection) }
        settled = await library.drain()
        XCTAssertTrue(settled)
    }

    private func request(profile: LocalProfileID) throws -> NativeChatToolReviewRequest {
        .init(id: UUID(), selection: .init(requestID: UUID(), windowID: UUID(), profileID: profile,
            grantID: ProjectGrantID(), grantRevision: 1,
            rootIdentity: try ProjectFileIdentity(bytes: Data("synthetic root".utf8)),
            displayName: "Synthetic fixture", persistence: .sessionOnly), sessionEpoch: UUID(),
            action: try .init(toolName: "createFile", relativePath: "fixture.txt",
                proposedContent: .init(observedUTF8: "synthetic")),
            approvalMode: .askForApproval, reason: .approvalMode)
    }
}
