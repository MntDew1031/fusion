import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeSubscriptionMutationProjectionTests: XCTestCase {
    func testExplicitCapabilityIntersectsGrantAndMutationModeRejectsCommands() throws {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
            tools: NativeWorkspaceToolLimits.toolNames)
        XCTAssertEqual(try NativeSubscriptionToolCatalog(configuration: configuration).names, NativeSubscriptionToolCatalog.readNames)
        let editing = try NativeSubscriptionToolCatalog(configuration: configuration, capability: .reviewedMutations)
        XCTAssertEqual(editing.names, NativeSubscriptionToolCatalog.readNames + NativeSubscriptionToolCatalog.mutationNames)
        XCTAssertNoThrow(try editing.validate("trashPath"))
        for name in ["runCommand", "Write", "Bash"] { XCTAssertThrowsError(try editing.validate(name)) }
        let onlyRead = try NativeWorkspaceConfiguration(grantID: configuration.grantId, tools: ["readFile"])
        XCTAssertEqual(try NativeSubscriptionToolCatalog(configuration: onlyRead, capability: .reviewedMutations).names, ["readFile"])
        let transfer = try NativeSubscriptionTransferLimits(frameBytes: 4096, replyBytesPerTurn: 4096, maximumProjectedTextUTF16Units: 4096)
        XCTAssertEqual(try NativeSubscriptionReadCapability(provider: .claude, verifiedVersion: "2.1.133", transfer: transfer, workspaceCapability: .reviewedMutations).workspaceCapability, .reviewedMutations)
        XCTAssertEqual(try NativeSubscriptionReadCapability(provider: .claude, verifiedVersion: "2.1.133", transfer: transfer, workspaceCapability: .reviewedCommands).workspaceCapability, .reviewedCommands)
        XCTAssertEqual(try NativeSubscriptionReadCapability(provider: .codex, verifiedVersion: NativeCodexProtocol.supportedVersion, transfer: transfer).workspaceCapability, .reads)
    }

    func testAllFiveNativeReviewsWriteExactDiskAndProjectOriginalVerifiedReceipt() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let first = "héllo 🌍\n\t\u{1}"
        let replacement = "larger 🌱\n\t\u{1}"
        let cases: [(String, NativeWorkspaceToolArguments, String?)] = [
            ("createFile", .init(path: "é.txt", text: first), first),
            ("replaceFile", .init(path: "é.txt", text: replacement, expectedHash: hash(first)), replacement),
            ("editFile", .init(path: "é.txt", expectedHash: hash(replacement), oldText: "larger", newText: "edited"), replacement.replacingOccurrences(of: "larger", with: "edited")),
            ("createDirectory", .init(path: "folder"), nil),
            ("movePath", .init(path: "é.txt", destination: "folder/moved.txt"), replacement.replacingOccurrences(of: "larger", with: "edited"))
        ]
        for (name, arguments, expectedText) in cases {
            let call = fixture.call(name, arguments)
            let before = try? Data(contentsOf: fixture.root.appendingPathComponent(arguments.path))
            var originalIdentity = stat()
            if name == "movePath" { XCTAssertEqual(lstat(fixture.root.appendingPathComponent(arguments.path).path, &originalIdentity), 0) }
            let result = try await fixture.approve(call) {
                XCTAssertEqual(try? Data(contentsOf: fixture.root.appendingPathComponent(arguments.path)), before)
                if name == "createDirectory" { XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("folder").path)) }
                if let target = arguments.destination { XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(target).path)) }
            }
            XCTAssertTrue(result.success, result.output)
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            let endpoint = fixture.root.appendingPathComponent(arguments.destination ?? arguments.path)
            if let expectedText {
                let bytes = try Data(contentsOf: endpoint)
                XCTAssertEqual(bytes, Data(expectedText.utf8))
                XCTAssertEqual(receipt["byteCount"] as? Int, bytes.count)
                XCTAssertEqual(receipt["sha256"] as? String, hash(expectedText))
            } else {
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: endpoint.path), [])
            }
            if name == "movePath" {
                var after = stat(); XCTAssertEqual(lstat(endpoint.path, &after), 0)
                XCTAssertEqual(after.st_ino, originalIdentity.st_ino)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(arguments.path).path))
            }
            let recovery = try XCTUnwrap(receipt["recoveryPath"] as? String)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(recovery + "/verified.json").path))
            let projection = try fixture.project(call, result)
            XCTAssertEqual(projection.sourceReceiptUTF8, Data(result.output.utf8))
            XCTAssertEqual(projection.sourceReceiptSHA256, Data(SHA256.hash(data: Data(result.output.utf8))))
            XCTAssertEqual(projection.textBlocks, [result.output])
            XCTAssertTrue(projection.publicationFence === fixture.binding.publicationFence)
            try projection.validateSource(call: call, result: result, expectedPublicationFence: fixture.binding.publicationFence)
            XCTAssertThrowsError(try NativeSubscriptionToolProjection.make(call: call, result: result,
                configuration: fixture.binding.configuration, expectedPublicationFence: fixture.binding.publicationFence, strategy: .nativeReceiptText))
            XCTAssertThrowsError(try NativeSubscriptionToolProjection.make(call: call, result: result,
                configuration: fixture.binding.configuration, expectedPublicationFence: fixture.binding.publicationFence,
                strategy: .claudeWholeFileBlocks, capability: .reviewedMutations))
        }
        XCTAssertEqual(fixture.approvals, 5); XCTAssertEqual(fixture.resumptions, 5); XCTAssertEqual(fixture.releases, 5)
    }

    func testActualFileReceiptRejectsSubstitutionMalformedFieldsAndForeignFence() async throws {
        let fixture = try await Fixture(); defer { fixture.close() }
        for (index, name) in ["createFile", "replaceFile"].enumerated() {
            let call = fixture.call(name, .init(path: "é.txt", text: "value" + String(index), expectedHash: index == 1 ? hash("value0") : nil))
            let result = try await fixture.approve(call) {}
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            for (key, value) in [("path", "e\u{301}.txt" as Any), ("byteCount", true as Any), ("byteCount", -1 as Any),
                                 ("byteCount", 0 as Any), ("sha256", String(repeating: "a", count: 64) as Any),
                                 ("status", "verified" as Any), ("recoveryPath", "../recovery" as Any), ("extra", 1 as Any), ("sha256", NSNull() as Any)] {
                var bad = object; bad[key] = value
                XCTAssertThrowsError(try fixture.project(call, fixture.result(bad)))
            }
            for key in object.keys {
                var bad = object; bad.removeValue(forKey: key)
                XCTAssertThrowsError(try fixture.project(call, fixture.result(bad)))
            }
            let foreign = NativeWorkspacePublicationFence(configuration: fixture.binding.configuration)
            XCTAssertThrowsError(try fixture.project(call, .init(success: true, output: result.output, publicationFence: foreign)))
            let projection = try fixture.project(call, result)
            XCTAssertThrowsError(try projection.validateSource(call: call, result: .init(success: true, output: result.output + " ", publicationFence: fixture.binding.publicationFence), expectedPublicationFence: fixture.binding.publicationFence))
        }
    }

    func testActualPathReceiptsRejectMalformedIdentityOperationAndDestination() async throws {
        let fixture = try await Fixture(); defer { fixture.close() }
        try Data("source".utf8).write(to: fixture.root.appendingPathComponent("source"))
        for call in [fixture.call("createDirectory", .init(path: "directory")), fixture.call("movePath", .init(path: "source", destination: "moved"))] {
            let result = try await fixture.approve(call) {}
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            for (key, value) in [("operation", "replaceFile" as Any), ("destination", "other" as Any), ("byteCount", true as Any), ("sha256", "invalid" as Any), ("identity", NSNull() as Any)] {
                var bad = object; bad[key] = value
                XCTAssertThrowsError(try fixture.project(call, fixture.result(bad)))
            }
            let identity = try XCTUnwrap(object["identity"] as? [String: Any])
            for (key, value) in [("device", 1 as Any), ("inode", "01" as Any), ("inode", "0" as Any),
                                 ("kind", "symlink" as Any), ("mode", 0 as Any), ("mode", true as Any),
                                 ("owner", -1 as Any), ("group", NSNull() as Any), ("extra", 1 as Any)] {
                var badIdentity = identity; badIdentity[key] = value
                var bad = object; bad["identity"] = badIdentity
                XCTAssertThrowsError(try fixture.project(call, fixture.result(bad)))
            }
        }
    }

    private func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
}

@MainActor
private final class Fixture {
    let root: URL
    let store = NativeAgentWorkspaceAccessStore()
    var binding: NativeWorkspaceRunBinding!
    var approvals = 0, resumptions = 0, releases = 0
    private var pendingHandlers = 0

    init() async throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-mutation-projection-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
        store.acquireMutationLease = { [weak self] _, _ in NativeAgentEditorMutationLease { self?.releases += 1 } }
        await store.replaceHost(host, selection: selection)
        store.requireApprovalForSession()
        binding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
    }

    func close() {
        store.disconnect()
        // Failed bounded waits may still own native commit descriptors. Preserve
        // that fixture's evidence instead of deleting underneath its handler.
        if pendingHandlers == 0 { try? FileManager.default.removeItem(at: root) }
    }
    func call(_ name: String, _ arguments: NativeWorkspaceToolArguments) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: binding.configuration.grantId, toolName: name, arguments: arguments)
    }
    func approve(_ call: NativeWorkspaceToolCall, before: () throws -> Void) async throws -> NativeWorkspaceToolResult {
        let binding = binding!
        let context = NativeWorkspaceToolExecutionContext(beginApproval: { await MainActor.run { self.approvals += 1 } },
            endApproval: { await MainActor.run { self.resumptions += 1 } })
        var settled: NativeWorkspaceToolResult?
        pendingHandlers += 1
        let task = Task {
            settled = await binding.handler(call, context)
            pendingHandlers -= 1
        }
        defer { task.cancel(); store.resolveReview(approved: false) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.pendingReview == nil && settled == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let review = try XCTUnwrap(store.pendingReview)
        try before()
        store.resolveReview(id: review.id, approved: true)
        while settled == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        return try XCTUnwrap(settled)
    }
    func result(_ object: [String: Any]) throws -> NativeWorkspaceToolResult {
        .init(success: true, output: String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self), publicationFence: binding.publicationFence)
    }
    func project(_ call: NativeWorkspaceToolCall, _ result: NativeWorkspaceToolResult) throws -> NativeSubscriptionToolProjection {
        try .make(call: call, result: result, configuration: binding.configuration,
                  expectedPublicationFence: binding.publicationFence, strategy: .nativeReceiptText, capability: .reviewedMutations)
    }
}
