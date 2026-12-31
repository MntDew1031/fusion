import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

final class NativeAgentMutationHunkSelectionTests: XCTestCase {
    private var root: URL!
    private let original = "first\nkeep\nlast\n"
    private let proposed = "FIRST\nkeep\nLAST\n"

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionAgentHunkSelection-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try write(original)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func call(_ host: NativeAgentWorkspaceHost) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: host.grantID, toolName: "replaceFile",
            arguments: .init(path: "file.txt", text: proposed, expectedHash: hash(original)))
    }

    private func write(_ text: String) throws { try Data(text.utf8).write(to: root.appendingPathComponent("file.txt")) }
    private func bytes() throws -> Data { try Data(contentsOf: root.appendingPathComponent("file.txt")) }

    private func assertPartialResult(_ result: NativeWorkspaceToolResult, call: NativeWorkspaceToolCall,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(result.success, result.output, file: file, line: line)
        let data = Data(result.output.utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], file: file, line: line)
        XCTAssertEqual(object["selectedHunkCount"] as? Int, 1, file: file, line: line)
        XCTAssertEqual(object["message"] as? String,
            "Applied 1 of 2 changes. The remaining changes were intentionally left out. Do not propose them again unless the user asks.",
            file: file, line: line)
        let proof = try XCTUnwrap(result.selectedMutation, file: file, line: line)
        XCTAssertNoThrow(try NativeSubscriptionMutationReceipt.validate(data, call: call, selected: proof), file: file, line: line)
        XCTAssertThrowsError(try NativeSubscriptionMutationReceipt.validate(data, call: call), file: file, line: line)
    }

    func testPartialWorkspaceResultExplainsIntentionalOmission() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let call = self.call(host)
        let review = try await host.prepareMutation(call)
        let selected = try await host.selectMutationHunks(reviewID: review.id, call: call, hunkIDs: [0])
        let result = await host.commitMutation(reviewID: selected.id, authorization: try .init(grantID: host.grantID))
        try assertPartialResult(result, call: call)
        XCTAssertEqual(try bytes(), Data("FIRST\nkeep\nlast\n".utf8))
    }

    func testPartialOutsideWorkspaceResultExplainsIntentionalOmission() async throws {
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true)
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "replaceFile", arguments: .init(path: root.appendingPathComponent("file.txt").path,
                text: proposed, expectedHash: hash(original)))
        let review = try await host.prepareMutation(call, allowOutsidePaths: true)
        let selected = try await host.selectMutationHunks(reviewID: review.id, call: call, hunkIDs: [0])
        let result = await host.commitMutation(reviewID: selected.id, authorization: try .init(grantID: host.grantID))
        try assertPartialResult(result, call: call)
        XCTAssertEqual(try bytes(), Data("FIRST\nkeep\nlast\n".utf8))
    }

    func testSelectingHunksMakesFreshReviewWithoutWritingAndSupersedesOldID() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let call = self.call(host), first = try await host.prepareMutation(call)
        let selected = try await host.selectMutationHunks(reviewID: first.id, call: call, hunkIDs: [1])
        XCTAssertNotEqual(selected.id, first.id)
        XCTAssertEqual(selected.callID, first.callID)
        XCTAssertEqual(selected.grantID, first.grantID)
        XCTAssertEqual(selected.sourceIdentity, first.sourceIdentity)
        XCTAssertEqual(selected.oldText, original)
        XCTAssertEqual(selected.newText, "first\nkeep\nLAST\n")
        XCTAssertEqual(try bytes(), Data(original.utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["file.txt"])
        let stale = await host.commitMutation(reviewID: first.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(stale.success)
        let result = await host.commitMutation(reviewID: selected.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try bytes(), Data(selected.newText.utf8))
        XCTAssertTrue(result.output.contains(hash(selected.newText)))
        let receipt = Data(result.output.utf8)
        XCTAssertThrowsError(try NativeSubscriptionMutationReceipt.validate(receipt, call: call))
        let verified = try XCTUnwrap(result.selectedMutation)
        XCTAssertNoThrow(try NativeSubscriptionMutationReceipt.validate(receipt, call: call, selected: verified))
        let differentCall = self.call(host)
        XCTAssertThrowsError(try NativeSubscriptionMutationReceipt.validate(receipt, call: differentCall, selected: verified))
        let replay = await host.commitMutation(reviewID: selected.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(replay.success)
    }

    func testSelectingAllHunksRetainsExactCompleteProposal() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let call = self.call(host), first = try await host.prepareMutation(call)
        let selected = try await host.selectMutationHunks(reviewID: first.id, call: call, hunkIDs: [0, 1])
        XCTAssertEqual(Data(selected.newText.utf8), Data(proposed.utf8))
        let result = await host.commitMutation(reviewID: selected.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try bytes(), Data(proposed.utf8))
    }

    func testForeignReviewCallAndInvalidHunksCannotWrite() async throws {
        let selections: [Set<Int>] = [[], [-1], [2], [0, 2]]
        for ids in selections {
            let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
            let call = self.call(host), review = try await host.prepareMutation(call)
            do {
                _ = try await host.selectMutationHunks(reviewID: review.id, call: call, hunkIDs: ids)
                XCTFail("Invalid hunk selection admitted")
            } catch { }
            XCTAssertEqual(try bytes(), Data(original.utf8))
        }
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let call = self.call(host), review = try await host.prepareMutation(call)
        do {
            _ = try await host.selectMutationHunks(reviewID: UUID(), call: call, hunkIDs: [0])
            XCTFail("Foreign review admitted")
        } catch { }
        do {
            _ = try await host.selectMutationHunks(reviewID: review.id, call: self.call(host), hunkIDs: [0])
            XCTFail("Foreign call admitted")
        } catch { }
        XCTAssertEqual(try bytes(), Data(original.utf8))
    }

    func testChangedSourceBeforeSelectionRefusesWithoutOverwriting() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let call = self.call(host), review = try await host.prepareMutation(call)
        try write("external change\n")
        do {
            _ = try await host.selectMutationHunks(reviewID: review.id, call: call, hunkIDs: [0])
            XCTFail("Stale source admitted")
        } catch { }
        XCTAssertEqual(try bytes(), Data("external change\n".utf8))
    }

    func testChangedSourceAfterSelectionRefusesAtNativeCommit() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let call = self.call(host), review = try await host.prepareMutation(call)
        let selected = try await host.selectMutationHunks(reviewID: review.id, call: call, hunkIDs: [0])
        try write("external change\n")
        let result = await host.commitMutation(reviewID: selected.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(result.success)
        XCTAssertEqual(try bytes(), Data("external change\n".utf8))
    }

    func testRejectedSelectionAndRevokedHostCannotWrite() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let call = self.call(host), review = try await host.prepareMutation(call)
        let selected = try await host.selectMutationHunks(reviewID: review.id, call: call, hunkIDs: [0])
        await host.cancelPendingMutation(reviewID: selected.id)
        let result = await host.commitMutation(reviewID: selected.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(result.success)
        let next = try await host.prepareMutation(call)
        await host.revoke()
        do {
            _ = try await host.selectMutationHunks(reviewID: next.id, call: call, hunkIDs: [0])
            XCTFail("Revoked host admitted selection")
        } catch { }
        XCTAssertEqual(try bytes(), Data(original.utf8))
    }
}
