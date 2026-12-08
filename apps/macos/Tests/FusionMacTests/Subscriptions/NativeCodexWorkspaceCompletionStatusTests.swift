import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceCompletionStatusTests: XCTestCase {
    func testProjectAuthenticationRequiresExactTurnAndTerminalProviderRejection() throws {
        let scope = NativeSubscriptionVendorScope.codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        var session = try NativeCodexWorkspaceSession(scope: scope, catalog: NativeSubscriptionToolCatalog(configuration: configuration), maximumCalls: 1)
        func frame(_ method: String, _ fields: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["method": method, "params": ["threadId": "thread"].merging(fields) { _, new in new }])
        }
        _ = try session.receive(frame("turn/started", ["turn": ["id": "turn", "status": "inProgress"]]))
        let failure = ["message": "Fixture", "codexErrorInfo": "unauthorized"]
        for (method, fields) in [
            ("error", ["error": failure, "turnId": "turn", "willRetry": false] as [String: Any]),
            ("turn/completed", ["turn": ["id": "turn", "status": "failed", "error": failure]])
        ] {
            XCTAssertThrowsError(try session.receive(frame(method, fields))) {
                XCTAssertEqual($0 as? NativeCodexTransportError, .signedOut)
            }
        }
        XCTAssertNil(try session.receive(frame("error", ["error": failure, "turnId": "turn", "willRetry": true])))
        for fields: [String: Any] in [
            ["error": failure, "turnId": "foreign", "willRetry": false],
            ["error": failure, "threadId": "foreign", "turnId": "turn", "willRetry": false],
            ["error": ["message": "unauthorized"], "turnId": "turn", "willRetry": false]
        ] {
            XCTAssertThrowsError(try session.receive(frame("error", fields))) {
                XCTAssertNotEqual($0 as? NativeCodexTransportError, .signedOut)
            }
        }
    }

    func testCompletionStatusAndSuccessMustMatchActualNativeOutcome() async throws {
        let cases: [(nativeSuccess: Bool, status: String, mirroredSuccess: Bool, accepted: Bool)] = [
            (true, "completed", true, true),
            (false, "failed", false, true),
            (true, "failed", true, false),
            (false, "completed", false, false),
            (true, "completed", false, false),
            (false, "failed", true, false),
            (true, "inProgress", true, false),
            (false, "unknown", false, false),
        ]

        for testCase in cases {
            var fixture = try await Fixture(nativeSuccess: testCase.nativeSuccess)
            if testCase.accepted {
                XCTAssertNoThrow(
                    try fixture.complete(status: testCase.status, success: testCase.mirroredSuccess),
                    "native=\(testCase.nativeSuccess) status=\(testCase.status) success=\(testCase.mirroredSuccess)"
                )
            } else {
                XCTAssertThrowsError(
                    try fixture.complete(status: testCase.status, success: testCase.mirroredSuccess),
                    "native=\(testCase.nativeSuccess) status=\(testCase.status) success=\(testCase.mirroredSuccess)"
                )
            }
            await fixture.remove()
        }
    }

    func testCompletionStillRequiresExactReceiptIdentityNamespaceAndPublication() async throws {
        for mutation in [CompletionMutation.receipt, .identity, .namespace] {
            var fixture = try await Fixture(nativeSuccess: true)
            XCTAssertThrowsError(try fixture.complete(status: "completed", success: true, mutation: mutation))
            await fixture.remove()
        }

        let fixture = try await Fixture(nativeSuccess: true)
        let foreign = NativeWorkspacePublicationFence(configuration: fixture.configuration)
        let substituted = NativeWorkspaceToolResult(
            success: fixture.result.success,
            output: fixture.result.output,
            publicationFence: foreign
        )
        XCTAssertThrowsError(
            try NativeSubscriptionToolProjection.make(
                call: fixture.nativeCall,
                result: substituted,
                configuration: fixture.configuration,
                expectedPublicationFence: fixture.binding.publicationFence,
                strategy: .nativeReceiptText
            )
        )
        await fixture.remove()
    }

    private enum CompletionMutation {
        case receipt, identity, namespace
    }

    private struct Fixture {
        let root: URL
        let host: NativeAgentWorkspaceHost
        let configuration: NativeWorkspaceConfiguration
        let binding: NativeWorkspaceRunBinding
        let nativeCall: NativeWorkspaceToolCall
        let result: NativeWorkspaceToolResult
        private let startedItem: [String: Any]
        private(set) var session: NativeCodexWorkspaceSession

        private static let threadID = "completion-thread"
        private static let turnID = "completion-turn"
        private static let callID = "completion-call"

        init(nativeSuccess: Bool) async throws {
            root = URL(fileURLWithPath: "/private/tmp/fusion-codex-completion-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let host = try NativeAgentWorkspaceHost(rootURL: root)
            self.host = host
            configuration = try NativeWorkspaceConfiguration(grantID: host.grantID, tools: ["readFile"])
            binding = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in
                await host.execute(call)
            }
            let path = nativeSuccess ? "present.txt" : "missing.txt"
            if nativeSuccess {
                try Data("Actual native UTF-8 receipt: é😀\n".utf8).write(to: root.appendingPathComponent(path))
            }
            let scope = NativeSubscriptionVendorScope.codex(
                session: UUID(),
                thread: try .init(Self.threadID),
                turn: try .init(Self.turnID)
            )
            session = try NativeCodexWorkspaceSession(
                scope: scope,
                catalog: NativeSubscriptionToolCatalog(configuration: configuration),
                maximumCalls: 1,
                namespace: "fusion"
            )
            startedItem = [
                "type": "dynamicToolCall",
                "id": Self.callID,
                "tool": "fusion_readFile",
                "namespace": "fusion",
                "arguments": ["path": path],
                "status": "inProgress",
                "contentItems": NSNull(),
                "success": NSNull(),
            ]
            _ = try session.receive(Self.event("turn/started", [
                "turn": ["id": Self.turnID, "status": "inProgress"],
            ]))
            _ = try session.receive(Self.event("item/started", ["item": startedItem]))
            let vendor = try session.reserve(Self.callback(path: path))
            nativeCall = NativeWorkspaceToolCall(
                callID: UUID().uuidString.lowercased(),
                grantID: configuration.grantId,
                toolName: "readFile",
                arguments: .init(path: path)
            )
            result = await binding.handler(nativeCall, .unmanaged)
            guard result.success == nativeSuccess else {
                throw NativeCodexWorkspaceCompletionStatusTestError.unexpectedNativeOutcome
            }
            let projection = try NativeSubscriptionToolProjection.make(
                call: nativeCall,
                result: result,
                configuration: configuration,
                expectedPublicationFence: binding.publicationFence,
                strategy: .nativeReceiptText
            )
            let reply = try NativeSubscriptionPreparedReply.encode(identity: vendor.identity, projection: projection)
            let admission = NativeSubscriptionPublicationAdmission(cancellation: .init(
                fence: binding.publicationFence,
                deadline: ContinuousClock.now.advanced(by: .seconds(10))
            ))
            try session.prepared(reply)
            try session.publishing(reply, admission)
            try admission.perform {}
        }

        mutating func complete(
            status: String,
            success: Bool,
            mutation: CompletionMutation? = nil
        ) throws {
            var item = startedItem
            item["status"] = status
            item["success"] = success
            item["contentItems"] = [["type": "inputText", "text": result.output]]
            switch mutation {
            case .receipt:
                item["contentItems"] = [["type": "inputText", "text": result.output + " "]]
            case .identity:
                item["id"] = "other-call"
            case .namespace:
                item["namespace"] = NSNull()
            case nil:
                break
            }
            _ = try session.receive(Self.event("item/completed", ["item": item]))
        }

        func remove() async {
            await host.revoke()
            try? FileManager.default.removeItem(at: root)
        }

        private static func callback(path: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "id": 0,
                "method": "item/tool/call",
                "params": [
                    "threadId": threadID,
                    "turnId": turnID,
                    "callId": callID,
                    "tool": "fusion_readFile",
                    "namespace": "fusion",
                    "arguments": ["path": path],
                ],
            ])
        }

        private static func event(_ method: String, _ fields: [String: Any]) throws -> Data {
            var params = fields
            params["threadId"] = threadID
            params["turnId"] = turnID
            return try JSONSerialization.data(withJSONObject: ["method": method, "params": params])
        }
    }
}

private enum NativeCodexWorkspaceCompletionStatusTestError: Error {
    case unexpectedNativeOutcome
}
