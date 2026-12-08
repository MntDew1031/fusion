import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

final class NativeSubscriptionCommandProjectionTests: XCTestCase {
    func testExplicitCommandCapabilityAndSchemaPreserveExistingAdmission() throws {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: NativeWorkspaceToolLimits.toolNames)
        let reads = try NativeSubscriptionToolCatalog(configuration: configuration)
        let mutations = try NativeSubscriptionToolCatalog(configuration: configuration, capability: .reviewedMutations)
        let commands = try NativeSubscriptionToolCatalog(configuration: configuration, capability: .reviewedCommands)
        XCTAssertEqual(reads.names, NativeSubscriptionToolCatalog.readNames)
        XCTAssertEqual(mutations.names, NativeSubscriptionToolCatalog.readNames + NativeSubscriptionToolCatalog.mutationNames)
        XCTAssertEqual(commands.names, mutations.names + ["runCommand"])
        XCTAssertFalse(NativeSubscriptionWorkspaceCapability.reads.allowsReviewedMutations)
        XCTAssertTrue(NativeSubscriptionWorkspaceCapability.reviewedCommands.allowsReviewedMutations)
        XCTAssertFalse(NativeSubscriptionWorkspaceCapability.reviewedMutations.allowsReviewedCommands)
        XCTAssertThrowsError(try commands.validate("trashPath"))
        let onlyRead = try NativeWorkspaceConfiguration(grantID: configuration.grantId, tools: ["readFile"])
        XCTAssertEqual(try NativeSubscriptionToolCatalog(configuration: onlyRead, capability: .reviewedCommands).names, ["readFile"])
        let transfer = try NativeSubscriptionTransferLimits(frameBytes: 4096, replyBytesPerTurn: 4096, maximumProjectedTextUTF16Units: 4096)
        XCTAssertEqual(try NativeSubscriptionReadCapability(provider: .claude, verifiedVersion: "2.1.133", transfer: transfer, workspaceCapability: .reviewedCommands).workspaceCapability, .reviewedCommands)
        let function = try XCTUnwrap(NativeCodexWorkspaceToolSpecifications.specifications(catalog: commands).first { $0["name"] as? String == "fusion_runCommand" })
        let schema = try XCTUnwrap(function["inputSchema"] as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(schema["required"] as? [String])), ["path", "command"])
        let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertEqual(Set(properties.keys), ["path", "command", "timeoutSeconds", "requestsNetwork"])
        XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
        XCTAssertEqual((properties["timeoutSeconds"] as? [String: Any])?["maximum"] as? Int, 120)
    }

    func testCommandArgumentsValidateActualUTF8AndExactOptionalInteger() throws {
        let command = String(repeating: "é", count: 4096)
        let valid: [[String: Any]] = [["path": ".", "command": command], ["path": "nested", "command": "printf hi", "timeoutSeconds": 120]]
        for value in valid {
            XCTAssertNoThrow(try NativeCodexWorkspaceToolSpecifications.validateArguments(value, tool: "runCommand"))
        }
        let invalid: [[String: Any]] = [
            ["path": ".", "command": command + "x"], ["path": ".", "command": ""], ["path": ".", "command": "x\0y"],
            ["path": "../escape", "command": "x"], ["path": "/absolute", "command": "x"],
            ["path": ".", "command": "x", "timeoutSeconds": true], ["path": ".", "command": "x", "timeoutSeconds": 1.5],
            ["path": ".", "command": "x", "timeoutSeconds": 0], ["path": ".", "command": "x", "timeoutSeconds": 121],
            ["path": ".", "command": "x", "timeoutSeconds": NSNull()], ["path": ".", "command": "x", "environment": ["HOME": "bad"]],
            ["path": ".", "command": "x", "text": "unrelated"], ["path": ".", "command": "x", "reviewID": "forged"]]
        for value in invalid {
            XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(value, tool: "runCommand"))
        }
    }

    func testRealNativeWorkerSuccessNonzeroTimeoutAndOutputLimitProjectExactReceipts() async throws {
        for (command, expectedStatus, success) in [
            ("printf 'native café\\n'; printf bytes > marker", "completed", true),
            ("printf 'failed output\\n'; printf changed > marker; exit 7", "completed", false),
            ("while :; do :; done", "timedOut", false),
            ("while :; do printf '0123456789012345678901234567890123456789012345678901234567890123456789'; done", "outputLimit", false)] {
            let fixture = try CommandProjectionFixture()
            let operation = try await fixture.prepare(command, timeout: expectedStatus == "timedOut" ? 1 : 5)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("marker").path))
            let result = await operation.binding.handler(operation.call, .unmanaged)
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            XCTAssertEqual(receipt["status"] as? String, expectedStatus, result.output)
            XCTAssertEqual(receipt["cleanupIncomplete"] as? Bool, false, result.output)
            XCTAssertEqual(result.success, success)
            let projection = try operation.project(result, executed: true)
            XCTAssertEqual(projection.sourceReceiptUTF8, Data(result.output.utf8))
            XCTAssertEqual(projection.sourceReceiptSHA256, Data(SHA256.hash(data: Data(result.output.utf8))))
            XCTAssertEqual(projection.nativeSuccess, result.success)
            XCTAssertEqual(projection.textBlocks, [result.output])
            XCTAssertThrowsError(try operation.project(result, executed: false))
            if expectedStatus == "completed" {
                XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("marker"), encoding: .utf8), success ? "bytes" : "changed")
            }
            let settled = await fixture.host.waitForSettlement()
            XCTAssertTrue(settled)
            if settled { try FileManager.default.removeItem(at: fixture.root) }
        }
    }

    func testActualNotLaunchedAndPreExecutionDenialKeepTruthfulFailureBytes() async throws {
        let fixture = try CommandProjectionFixture()
        let operation = try await fixture.prepare("printf should-not-run > marker")
        await fixture.host.cancelPending(reviewID: operation.review.id)
        let result = await operation.binding.handler(operation.call, .unmanaged)
        XCTAssertFalse(result.success)
        let projection = try operation.project(result, executed: true)
        XCTAssertEqual(projection.textBlocks, [result.output])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("marker").path))
        let denial = NativeWorkspaceToolResult(success: false, output: "The command was declined. No command was launched.", publicationFence: operation.binding.publicationFence)
        XCTAssertEqual(try operation.project(denial, executed: false).sourceReceiptUTF8, Data(denial.output.utf8))
        XCTAssertThrowsError(try operation.project(denial, executed: true))
        XCTAssertThrowsError(try NativeSubscriptionToolProjection.make(call: operation.call, result: result, configuration: operation.binding.configuration,
            expectedPublicationFence: operation.binding.publicationFence, strategy: .nativeReceiptText, capability: .reviewedMutations, commandExecuted: true))
        XCTAssertThrowsError(try NativeSubscriptionToolProjection.make(call: operation.call, result: result, configuration: operation.binding.configuration,
            expectedPublicationFence: operation.binding.publicationFence, strategy: .claudeWholeFileBlocks, capability: .reviewedCommands, commandExecuted: true))
        await fixture.host.revoke(); try FileManager.default.removeItem(at: fixture.root)
    }

    func testActualWorkerReceiptRejectsMalformedFlagsTypesDuplicateKeysAndForeignFence() async throws {
        let fixture = try CommandProjectionFixture()
        let operation = try await fixture.prepare("printf output")
        let result = await operation.binding.handler(operation.call, .unmanaged)
        XCTAssertTrue(result.success, result.output)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        for (key, value) in [("exitCode", true as Any), ("exitCode", -1 as Any), ("exitCode", 256 as Any),
            ("status", "notLaunched" as Any), ("launched", false as Any), ("cleanupIncomplete", true as Any),
            ("truncated", 0 as Any), ("timedOut", true as Any), ("workspaceChanged", NSNull() as Any),
            ("terminationSignal", 9 as Any), ("extra", "foreign" as Any), ("output", String(repeating: "x", count: 196609) as Any)] {
            var bad = object; bad[key] = value
            let output = String(decoding: try JSONSerialization.data(withJSONObject: bad), as: UTF8.self)
            XCTAssertThrowsError(try operation.project(.init(success: true, output: output, publicationFence: operation.binding.publicationFence), executed: true))
        }
        for key in ["status", "output", "truncated", "timedOut", "cancelled", "launched", "cleanupIncomplete", "workspaceChanged", "message"] {
            var bad = object; bad.removeValue(forKey: key)
            let output = String(decoding: try JSONSerialization.data(withJSONObject: bad), as: UTF8.self)
            XCTAssertThrowsError(try operation.project(.init(success: true, output: output, publicationFence: operation.binding.publicationFence), executed: true))
        }
        let duplicated = "{\"status\":\"completed\"," + result.output.dropFirst()
        XCTAssertThrowsError(try operation.project(.init(success: true, output: duplicated, publicationFence: operation.binding.publicationFence), executed: true))
        let foreign = NativeWorkspacePublicationFence(configuration: operation.binding.configuration)
        XCTAssertThrowsError(try operation.project(.init(success: true, output: result.output, publicationFence: foreign), executed: true))
        let settled = await fixture.host.waitForSettlement(); XCTAssertTrue(settled)
        if settled { try FileManager.default.removeItem(at: fixture.root) }
    }
}

private struct CommandProjectionOperation {
    let review: NativeAgentCommandReview
    let binding: NativeWorkspaceRunBinding
    let call: NativeWorkspaceToolCall
    func project(_ result: NativeWorkspaceToolResult, executed: Bool) throws -> NativeSubscriptionToolProjection {
        try .make(call: call, result: result, configuration: binding.configuration,
                  expectedPublicationFence: binding.publicationFence, strategy: .nativeReceiptText,
                  capability: .reviewedCommands, commandExecuted: executed)
    }
}
private struct CommandProjectionFixture {
    let root: URL
    let host: NativeAgentCommandHost
    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-command-projection-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased())
    }
    func prepare(_ command: String, timeout: Int = 5) async throws -> CommandProjectionOperation {
        let review = try await host.prepare(command: command, timeoutSeconds: timeout)
        let binding = try NativeWorkspaceRunBinding(configuration: NativeWorkspaceConfiguration(grantID: host.grantID, tools: ["runCommand"])) { _, context in
            guard let fence = context.publicationFence else { return .init(success: false, output: "Missing native fence") }
            return await host.execute(reviewID: review.id, authorization: fence)
        }
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID, toolName: "runCommand",
            arguments: .init(path: ".", command: command, timeoutSeconds: timeout))
        return .init(review: review, binding: binding, call: call)
    }
}
