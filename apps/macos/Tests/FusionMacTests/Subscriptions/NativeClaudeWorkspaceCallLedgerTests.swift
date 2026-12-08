import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeWorkspaceCallLedgerTests: XCTestCase {
    func test75LRefusalCanDiscardOnlyUnreservedFactsAndKeepsReplayTombstone() throws {
        let fixture = try fixture()
        let call = try fixture.call()
        var unreserved = try fixture.ledger()
        try mirror(call, into: &unreserved)
        try unreserved.discardUnreserved(call.identity.call)
        XCTAssertTrue(unreserved.isSettled)
        XCTAssertThrowsError(try mirror(call, into: &unreserved))
        var reserved = try fixture.ledger()
        _ = try reserve(call, in: &reserved)
        XCTAssertThrowsError(try reserved.discardUnreserved(call.identity.call))
        XCTAssertTrue(reserved.failed)
    }

    func testTwoSingletonMirrorsUnderOneMessageWaitForAssociationAndStreamOrder() async throws {
        let fixture = try fixture()
        var ledger = try fixture.ledger()
        let a = try fixture.call(id: "a", path: "a.txt", rpc: 2)
        let b = try fixture.call(id: "b", path: "b.txt", rpc: 3)
        try stream(a, index: 0, into: &ledger)
        try mirror(a, into: &ledger)
        try stream(b, index: 1, into: &ledger)
        try mirror(b, into: &ledger)
        try ledger.recordCallback(b)
        XCTAssertNil(try ledger.reserveNext(), "B cannot overtake A")
        try ledger.recordCallback(a)
        XCTAssertNil(try ledger.reserveNext(), "Message stop is a separate required fact")
        try ledger.recordMessageStopped(XCTUnwrap(a.identity.message))
        let first = try XCTUnwrap(ledger.reserveNext())
        XCTAssertEqual(first.call.identity, a.identity)
        XCTAssertNil(try ledger.reserveNext(), "Only one native call may be active")
        try await finish(first, fixture: fixture, ledger: &ledger, echoBeforeAck: true, success: true)
        XCTAssertFalse(ledger.isSettled)
        let second = try XCTUnwrap(ledger.reserveNext())
        XCTAssertEqual(second.call.identity, b.identity)
        try await finish(second, fixture: fixture, ledger: &ledger, echoBeforeAck: false, success: true)
        XCTAssertTrue(ledger.isSettled)
        try ledger.finish()
        XCTAssertTrue(ledger.finished)
        XCTAssertThrowsError(try ledger.reserveNext())
    }

    func testNativeSuccessAndFailureRequireBothPhysicalWriteAcknowledgementAndExactEcho() async throws {
        for success in [true, false] {
            for earlyEcho in [true, false] {
                let fixture = try fixture()
                var ledger = try fixture.ledger()
                let call = try fixture.call(path: success ? "a.txt" : "missing.txt")
                let reservation = try reserve(call, in: &ledger)
                try await finish(reservation, fixture: fixture, ledger: &ledger,
                                 echoBeforeAck: earlyEcho, success: success)
                XCTAssertTrue(ledger.isSettled)
            }
        }
    }

    func testAlteredMessageNameOrByteExactArgumentPoisonsAssociation() throws {
        for change in ["message", "name", "unicode"] {
            let fixture = try fixture()
            var ledger = try fixture.ledger()
            let call = try fixture.call(path: "é.txt")
            try stream(call, index: 0, into: &ledger)
            XCTAssertThrowsError(try ledger.recordMirror(
                message: change == "message" ? .init("foreign") : XCTUnwrap(call.identity.message),
                toolUse: call.identity.call, name: change == "name" ? "listDirectory" : "readFile",
                arguments: change == "unicode" ? Data(#"{"path":"e\u0301.txt"}"#.utf8) : call.argumentsJSON))
            XCTAssertTrue(ledger.failed)
            XCTAssertThrowsError(try mirror(call, into: &ledger), "Rejected facts cannot later be repaired into authority")
        }
    }

    func testUnconsumedAdmissionWrongEchoAndCancelledWriteNeverSettle() async throws {
        for failure in ["unwritten", "receipt", "success", "cancelled"] {
            let fixture = try fixture()
            var ledger = try fixture.ledger()
            let reservation = try reserve(fixture.call(), in: &ledger)
            try ledger.nativeStarted(reservation.token)
            let reply = try await fixture.reply(reservation.call, success: true)
            try ledger.prepared(reply, for: reservation.token)
            let admission = fixture.admission()
            let write = try ledger.publicationBegan(reservation.token, admission: admission)
            switch failure {
            case "unwritten":
                XCTAssertThrowsError(try ledger.publicationSucceeded(write))
            case "receipt":
                XCTAssertThrowsError(try ledger.recordEcho(toolUse: reservation.call.identity.call,
                    blocks: reply.projection.textBlocks + ["extra"], nativeSuccess: true))
            case "success":
                XCTAssertThrowsError(try ledger.recordEcho(toolUse: reservation.call.identity.call,
                    blocks: reply.projection.textBlocks, nativeSuccess: false))
            default:
                try admission.perform {}
                try ledger.recordEcho(toolUse: reservation.call.identity.call,
                    blocks: reply.projection.textBlocks, nativeSuccess: true)
                ledger.reject() // Includes partial/failed physical I/O: never acknowledge it.
                XCTAssertThrowsError(try ledger.publicationSucceeded(write))
            }
            XCTAssertTrue(ledger.failed)
            XCTAssertFalse(ledger.isSettled)
        }
    }

    func testEchoBeforePublicationAndForeignRunTokensAreRejected() async throws {
        let fixture = try fixture()
        var ledger = try fixture.ledger()
        let call = try fixture.call()
        let reservation = try reserve(call, in: &ledger)
        var foreign = try fixture.ledger()
        _ = try reserve(call, in: &foreign)
        XCTAssertThrowsError(try foreign.nativeStarted(reservation.token))
        try ledger.nativeStarted(reservation.token)
        let reply = try await fixture.reply(call, success: true)
        try ledger.prepared(reply, for: reservation.token)
        XCTAssertThrowsError(try ledger.recordEcho(toolUse: call.identity.call,
            blocks: reply.projection.textBlocks, nativeSuccess: true))
        XCTAssertFalse(ledger.isSettled)
    }

    func testReplayTombstonesSurviveResultPayloadRelease() async throws {
        let fixture = try fixture()
        var ledger = try fixture.ledger()
        let first = try fixture.call()
        let reservation = try reserve(first, in: &ledger)
        try await finish(reservation, fixture: fixture, ledger: &ledger, echoBeforeAck: true, success: true)
        XCTAssertTrue(ledger.isSettled)
        // A fresh RPC and control ID must not reuse the settled tool-use ID.
        let repeated = try fixture.call(rpc: 9)
        XCTAssertThrowsError(try ledger.recordCallback(repeated))
        XCTAssertTrue(ledger.failed)
    }

    func testHandshakeReplayMissingFactsAndCallLimitRefuseTerminal() throws {
        let fixture = try fixture()
        let call = try fixture.call()
        var reusedRPC = try NativeClaudeWorkspaceCallLedger(scope: fixture.scope,
            catalog: fixture.catalog, handshakeRPCs: [.integer(2)])
        XCTAssertThrowsError(try reusedRPC.recordCallback(call))
        var reusedOuter = try NativeClaudeWorkspaceCallLedger(scope: fixture.scope,
            catalog: fixture.catalog, handshakeOuterControls: [XCTUnwrap(call.identity.outerControl)])
        XCTAssertThrowsError(try reusedOuter.recordCallback(call))
        var missing = try fixture.ledger()
        try missing.recordCallback(call)
        XCTAssertNil(try missing.reserveNext())
        XCTAssertFalse(missing.isSettled)
        XCTAssertThrowsError(try missing.finish())
        var limited = try NativeClaudeWorkspaceCallLedger(scope: fixture.scope, catalog: fixture.catalog, maximumCalls: 1)
        try stream(call, index: 0, into: &limited)
        XCTAssertThrowsError(try stream(fixture.call(id: "second", rpc: 3), index: 1, into: &limited))
    }

    func testAllFiveMutationCallsRequireAgreementAndExactDeclinedReplySettlement() throws {
        for (tool, fields) in mutationArguments {
            let fixture = try MutationFixture()
            var ledger = try fixture.ledger()
            let call = try fixture.call(tool: tool, fields: fields)
            try ledger.recordCallback(call)
            XCTAssertNil(try ledger.reserveNext())
            try stream(call, index: 0, into: &ledger)
            // Whitespace/JSON spelling is not semantic text normalization.
            try ledger.recordMirror(message: XCTUnwrap(call.identity.message), toolUse: call.identity.call,
                name: tool, arguments: Data(" \n".utf8) + call.argumentsJSON + Data(" ".utf8))
            XCTAssertNil(try ledger.reserveNext())
            try ledger.recordMessageStopped(XCTUnwrap(call.identity.message))
            let reservation = try XCTUnwrap(ledger.reserveNext())
            XCTAssertEqual(reservation.call.identity, call.identity)
            XCTAssertEqual(reservation.call.argumentsJSON, call.argumentsJSON)
            XCTAssertNil(try ledger.reserveNext())
            try ledger.nativeStarted(reservation.token)
            // Pure native-decline projection seam: no write execution is claimed.
            let reply = try fixture.declinedReply(call)
            try ledger.prepared(reply, for: reservation.token)
            let admission = fixture.admission()
            let write = try ledger.publicationBegan(reservation.token, admission: admission)
            try ledger.recordEcho(toolUse: call.identity.call, blocks: reply.projection.textBlocks, nativeSuccess: false)
            XCTAssertFalse(ledger.isSettled)
            try admission.perform {}
            try ledger.publicationSucceeded(write)
            XCTAssertTrue(ledger.isSettled)
            XCTAssertThrowsError(try ledger.recordCallback(call), "Mutation replay must retain its identity tombstone")
            XCTAssertTrue(ledger.failed)
        }
    }

    func testEveryMutationFieldMismatchPoisonsStreamMirrorAndCallbackAssociation() throws {
        for (tool, fields) in mutationArguments {
            for field in fields.keys {
                var changed = fields
                changed[field] = field == "expectedHash" ? String(repeating: "b", count: 64) : "different"
                for source in 0..<3 {
                    let fixture = try MutationFixture()
                    var ledger = try fixture.ledger()
                    let original = try fixture.call(tool: tool, fields: fields)
                    let mismatch = try fixture.call(tool: tool, fields: changed)
                    XCTAssertThrowsError(try recordFacts(original, replacing: source, with: mismatch, ledger: &ledger), "\(tool).\(field) source \(source)") {
                        XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidIdentity)
                    }
                    XCTAssertTrue(ledger.failed)
                    XCTAssertThrowsError(try ledger.reserveNext(), "Later matching facts cannot repair a rejected mutation")
                }
            }
        }
    }

    func testMutationUnicodeNormalizationDifferenceCannotSubstituteAnyTextArgument() throws {
        for (tool, fields) in mutationArguments {
            for field in fields.keys where field != "expectedHash" {
                var composed = fields, decomposed = fields
                composed[field] = "é"; decomposed[field] = "e\u{0301}"
                for source in 0..<3 {
                    let fixture = try MutationFixture()
                    var ledger = try fixture.ledger()
                    let original = try fixture.call(tool: tool, fields: composed)
                    let mismatch = try fixture.call(tool: tool, fields: decomposed)
                    XCTAssertThrowsError(try recordFacts(original, replacing: source, with: mismatch, ledger: &ledger)) {
                        XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidIdentity)
                    }
                    XCTAssertTrue(ledger.failed)
                }
            }
        }
    }

    func testReadQueryAndRangeValuesRemainPartOfThreeSourceAgreement() throws {
        let cases: [(String, [String: Any], [String: Any])] = [
            ("searchFiles", ["path": ".", "query": "é"], ["path": ".", "query": "e\u{0301}"]),
            ("readFileRange", ["path": "a", "startLine": 1, "maxLines": 2], ["path": "a", "startLine": 2, "maxLines": 2]),
            ("readFileRange", ["path": "a", "startLine": 1, "maxLines": 2], ["path": "a", "startLine": 1, "maxLines": 3])
        ]
        for (tool, fields, changed) in cases {
            for source in 0..<3 {
                let fixture = try MutationFixture()
                var ledger = try fixture.ledger()
                let original = try fixture.call(tool: tool, fields: fields)
                let mismatch = try fixture.call(tool: tool, fields: changed)
                XCTAssertThrowsError(try recordFacts(original, replacing: source, with: mismatch, ledger: &ledger)) {
                    XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidIdentity)
                }
                XCTAssertTrue(ledger.failed)
            }
        }
    }

    func testReadOnlyLedgerRejectsEveryMutationSourceAndMutationCatalogRejectsCommands() throws {
        let mutationFixture = try MutationFixture()
        let readCatalog = try NativeSubscriptionToolCatalog(configuration: mutationFixture.configuration)
        for (tool, fields) in mutationArguments {
            let call = try mutationFixture.call(tool: tool, fields: fields)
            for source in 0..<3 {
                var ledger = try NativeClaudeWorkspaceCallLedger(scope: mutationFixture.scope, catalog: readCatalog)
                XCTAssertThrowsError(try recordFact(call, source: source, index: 0, ledger: &ledger)) {
                    XCTAssertEqual($0 as? NativeSubscriptionToolError, .unsupported)
                }
                XCTAssertTrue(ledger.failed)
            }
        }
        var ledger = try mutationFixture.ledger()
        let command = NativeSubscriptionVendorCall(identity: try mutationFixture.call(tool: "createDirectory", fields: ["path": "a"]).identity,
            nativeToolName: "runCommand", argumentsJSON: Data(#"{"path":".","command":"pwd"}"#.utf8))
        XCTAssertThrowsError(try ledger.recordCallback(command))
        XCTAssertTrue(ledger.failed)
    }

    func testMutationArgumentBudgetChargesOriginalBytesIndependentlyForEachSource() throws {
        let fixture = try MutationFixture()
        // Large legal whitespace must be charged despite the small decoded key.
        let padded = Data("{".utf8) + Data(repeating: 32, count: 1_800_000) + Data(#""path":"a","text":""}"#.utf8)
        var ledger = try fixture.ledger()
        for index in 0..<4 {
            let call = try fixture.call(tool: "createFile", arguments: padded, index: index)
            for source in 0..<3 { try recordFact(call, source: source, index: index, ledger: &ledger) }
        }
        XCTAssertFalse(ledger.failed, "Three source budgets are independent, not a combined 8 MiB allowance")
        let next = try fixture.call(tool: "createFile", arguments: padded, index: 4)
        // Copying the pure ledger lets each source cross its own unchanged cap.
        for source in 0..<3 {
            var exhausted = ledger
            XCTAssertThrowsError(try recordFact(next, source: source, index: 4, ledger: &exhausted)) {
                XCTAssertEqual($0 as? NativeSubscriptionToolError, .limit)
            }
            XCTAssertTrue(exhausted.failed)
        }
    }

    func testCommandAgreementSettlesExactDeclinedReplyAndRetainsReplayTombstone() throws {
        let timeouts: [Int?] = [nil, 1, 30, 120]
        for timeout in timeouts {
            let fixture = try MutationFixture(capability: .reviewedCommands)
            var fields: [String: Any] = ["path": ".", "command": "printf café"]
            if let timeout { fields["timeoutSeconds"] = timeout }
            let call = try fixture.call(tool: "runCommand", fields: fields)
            var ledger = try fixture.ledger()
            let reservation = try reserve(call, in: &ledger)
            XCTAssertEqual(reservation.call.argumentsJSON, call.argumentsJSON)
            try ledger.nativeStarted(reservation.token)
            // Pre-execution native denial only: this schema test claims no command launch.
            let reply = try fixture.declinedReply(call)
            XCTAssertFalse(reply.projection.nativeSuccess)
            XCTAssertEqual(reply.projection.textBlocks.count, 1)
            try ledger.prepared(reply, for: reservation.token)
            let admission = fixture.admission()
            let write = try ledger.publicationBegan(reservation.token, admission: admission)
            try ledger.recordEcho(toolUse: call.identity.call, blocks: reply.projection.textBlocks, nativeSuccess: false)
            XCTAssertFalse(ledger.isSettled)
            try admission.perform {}
            try ledger.publicationSucceeded(write)
            XCTAssertTrue(ledger.isSettled)
            XCTAssertThrowsError(try ledger.recordCallback(call))
            XCTAssertTrue(ledger.failed)
        }
    }

    func testEveryCommandSourceMustAgreeOnPathBytesCommandBytesAndOptionalTimeoutPresence() throws {
        let originalFields: [String: Any] = ["path": "src", "command": "printf café", "timeoutSeconds": 30]
        var variants: [[String: Any]] = []
        let changes: [(String, Any)] = [("path", "other"), ("command", "printf changed"),
            ("command", "printf cafe\u{0301}"), ("timeoutSeconds", 31)]
        for (name, value) in changes {
            var changed = originalFields; changed[name] = value; variants.append(changed)
        }
        var omitted = originalFields; omitted.removeValue(forKey: "timeoutSeconds"); variants.append(omitted)
        for changed in variants {
            for source in 0..<3 {
                let fixture = try MutationFixture(capability: .reviewedCommands)
                let original = try fixture.call(tool: "runCommand", fields: originalFields)
                let mismatch = try fixture.call(tool: "runCommand", fields: changed)
                var ledger = try fixture.ledger()
                XCTAssertThrowsError(try recordFacts(original, replacing: source, with: mismatch, ledger: &ledger)) {
                    XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidIdentity)
                }
                XCTAssertTrue(ledger.failed)
                XCTAssertThrowsError(try ledger.reserveNext())
            }
        }
    }

    func testReadAndMutationCatalogsRejectCommandAtEachSourceEvenWithBroaderGrant() throws {
        let fixture = try MutationFixture(capability: .reviewedCommands)
        let command = try fixture.call(tool: "runCommand", fields: ["path": ".", "command": "pwd"])
        for capability in [NativeSubscriptionWorkspaceCapability.reads, .reviewedMutations] {
            let catalog = try NativeSubscriptionToolCatalog(configuration: fixture.configuration, capability: capability)
            for source in 0..<3 {
                var ledger = try NativeClaudeWorkspaceCallLedger(scope: fixture.scope, catalog: catalog)
                XCTAssertThrowsError(try recordFact(command, source: source, index: 0, ledger: &ledger)) {
                    XCTAssertEqual($0 as? NativeSubscriptionToolError, .unsupported)
                }
                XCTAssertTrue(ledger.failed)
            }
        }
    }

    func testCommandDuplicatesAndOriginalByteBudgetRemainIndependentPerSource() throws {
        let fixture = try MutationFixture(capability: .reviewedCommands)
        let original = try fixture.call(tool: "runCommand", fields: ["path": ".", "command": "pwd"])
        for raw in [#"{"path":".","command":"pwd","\u0063ommand":"ls"}"#,
                    #"{"path":".","command":"pwd","timeoutSeconds":30,"timeoutSeconds":31}"#] {
            let changed = NativeSubscriptionVendorCall(identity: original.identity, nativeToolName: "runCommand", argumentsJSON: Data(raw.utf8))
            for source in 0..<3 {
                var ledger = try fixture.ledger()
                XCTAssertThrowsError(try recordFact(changed, source: source, index: 0, ledger: &ledger))
                XCTAssertTrue(ledger.failed)
            }
        }
        let padded = Data("{".utf8) + Data(repeating: 32, count: 1_800_000) + Data(#""path":".","command":"pwd"}"#.utf8)
        var ledger = try fixture.ledger()
        for index in 0..<4 {
            let call = try fixture.call(tool: "runCommand", arguments: padded, index: index)
            for source in 0..<3 { try recordFact(call, source: source, index: index, ledger: &ledger) }
        }
        XCTAssertFalse(ledger.failed)
        let next = try fixture.call(tool: "runCommand", arguments: padded, index: 4)
        for source in 0..<3 {
            var exhausted = ledger
            XCTAssertThrowsError(try recordFact(next, source: source, index: 4, ledger: &exhausted)) {
                XCTAssertEqual($0 as? NativeSubscriptionToolError, .limit)
            }
            XCTAssertTrue(exhausted.failed)
        }
    }

    private func recordFacts(_ original: NativeSubscriptionVendorCall, replacing source: Int,
                             with changed: NativeSubscriptionVendorCall,
                             ledger: inout NativeClaudeWorkspaceCallLedger) throws {
        for current in 0..<3 {
            try recordFact(current == source ? changed : original, source: current, index: 0, ledger: &ledger)
        }
    }
    private func recordFact(_ call: NativeSubscriptionVendorCall, source: Int, index: Int,
                            ledger: inout NativeClaudeWorkspaceCallLedger) throws {
        switch source {
        case 0: try stream(call, index: index, into: &ledger)
        case 1: try mirror(call, into: &ledger)
        default: try ledger.recordCallback(call)
        }
    }
    private var mutationArguments: [(String, [String: Any])] {
        let hash = String(repeating: "a", count: 64)
        return [("createFile", ["path": "a.txt", "text": "created"]),
                ("replaceFile", ["path": "a.txt", "text": "replaced", "expectedHash": hash]),
                ("editFile", ["path": "a.txt", "expectedHash": hash, "oldText": "before", "newText": "after"]),
                ("createDirectory", ["path": "folder"]), ("movePath", ["path": "a.txt", "destination": "b.txt"])]
    }
    private struct MutationFixture {
        let configuration: NativeWorkspaceConfiguration
        let catalog: NativeSubscriptionToolCatalog
        let fence: NativeWorkspacePublicationFence
        let scope = NativeSubscriptionVendorScope.claude(session: UUID())
        init(capability: NativeSubscriptionWorkspaceCapability = .reviewedMutations) throws {
            configuration = try .init(grantID: UUID().uuidString.lowercased(),
                tools: NativeSubscriptionToolCatalog.readNames + NativeSubscriptionToolCatalog.mutationNames
                    + (capability.allowsReviewedCommands ? ["runCommand"] : []))
            catalog = try .init(configuration: configuration, capability: capability)
            fence = .init(configuration: configuration)
        }
        func ledger() throws -> NativeClaudeWorkspaceCallLedger { try .init(scope: scope, catalog: catalog) }
        func call(tool: String, fields: [String: Any], index: Int = 0) throws -> NativeSubscriptionVendorCall {
            try call(tool: tool, arguments: JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), index: index)
        }
        func call(tool: String, arguments: Data, index: Int = 0) throws -> NativeSubscriptionVendorCall {
            let rpc = index + 2, id = "mutation-\(index)"
            // Preserve the original argument slice, including whitespace and escapes.
            let prefix = "{\"type\":\"control_request\",\"request_id\":\"control-\(rpc)\",\"request\":{\"subtype\":\"mcp_message\",\"server_name\":\"fusion\",\"message\":{\"jsonrpc\":\"2.0\",\"id\":\(rpc),\"method\":\"tools/call\",\"params\":{\"name\":\"\(tool)\",\"arguments\":"
            let suffix = ",\"_meta\":{\"claudecode/toolUseId\":\"\(id)\",\"progressToken\":\(rpc)}}}}}"
            return try NativeClaudeWorkspaceCall.decode(Data(prefix.utf8) + arguments + Data(suffix.utf8),
                scope: scope, messageID: .init("message"), toolUseID: .init(id), expectedNativeToolName: tool, catalog: catalog)
        }
        func declinedReply(_ vendor: NativeSubscriptionVendorCall) throws -> NativeSubscriptionPreparedReply {
            let args = try JSONDecoder().decode(NativeWorkspaceToolArguments.self, from: vendor.argumentsJSON)
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId,
                toolName: vendor.nativeToolName, arguments: args)
            let result = NativeWorkspaceToolResult(success: false, output: "The native review declined this change.", publicationFence: fence)
            let projection = try NativeSubscriptionToolProjection.make(call: call, result: result,
                configuration: configuration, expectedPublicationFence: fence, strategy: .nativeReceiptText,
                capability: catalog.capability)
            return try NativeSubscriptionPreparedReply.encode(identity: vendor.identity, projection: projection)
        }
        func admission() -> NativeSubscriptionPublicationAdmission {
            .init(cancellation: .init(fence: fence, deadline: .now.advanced(by: .seconds(20))))
        }
    }

    private func stream(_ call: NativeSubscriptionVendorCall, index: Int,
                        into ledger: inout NativeClaudeWorkspaceCallLedger) throws {
        try ledger.recordStream(message: XCTUnwrap(call.identity.message), index: index,
            toolUse: call.identity.call, name: call.nativeToolName, arguments: call.argumentsJSON)
    }
    private func mirror(_ call: NativeSubscriptionVendorCall,
                        into ledger: inout NativeClaudeWorkspaceCallLedger) throws {
        try ledger.recordMirror(message: XCTUnwrap(call.identity.message), toolUse: call.identity.call,
            name: call.nativeToolName, arguments: call.argumentsJSON)
    }
    private func reserve(_ call: NativeSubscriptionVendorCall,
                         in ledger: inout NativeClaudeWorkspaceCallLedger) throws -> NativeClaudeWorkspaceCallLedger.Reservation {
        try stream(call, index: 0, into: &ledger)
        try ledger.recordCallback(call) // Callback can precede mirror without granting dispatch.
        XCTAssertNil(try ledger.reserveNext())
        try mirror(call, into: &ledger)
        try ledger.recordMessageStopped(XCTUnwrap(call.identity.message))
        return try XCTUnwrap(ledger.reserveNext())
    }
    private func finish(_ reservation: NativeClaudeWorkspaceCallLedger.Reservation, fixture: Fixture,
                        ledger: inout NativeClaudeWorkspaceCallLedger, echoBeforeAck: Bool, success: Bool) async throws {
        try ledger.nativeStarted(reservation.token)
        let reply = try await fixture.reply(reservation.call, success: success)
        try ledger.prepared(reply, for: reservation.token)
        let admission = fixture.admission()
        let write = try ledger.publicationBegan(reservation.token, admission: admission)
        try admission.perform {} // Pure-ledger seam, not a claim of subprocess/pipe coverage.
        if echoBeforeAck {
            try ledger.recordEcho(toolUse: reservation.call.identity.call,
                                  blocks: reply.projection.textBlocks, nativeSuccess: success)
            XCTAssertFalse(ledger.isSettled, "An early echo cannot replace a physical write acknowledgement")
            XCTAssertNil(try ledger.reserveNext())
        }
        try ledger.publicationSucceeded(write)
        if !echoBeforeAck {
            XCTAssertFalse(ledger.isSettled, "A physical write without its exact echo is incomplete")
            try ledger.recordEcho(toolUse: reservation.call.identity.call,
                                  blocks: reply.projection.textBlocks, nativeSuccess: success)
        }
    }

    private func fixture() throws -> Fixture {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-claude-call-ledger-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("First native UTF-8 file é😀\n".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("Second native file.\n".utf8).write(to: root.appendingPathComponent("b.txt"))
        let host = try NativeAgentWorkspaceHost(rootURL: root)
        let configuration = try NativeWorkspaceConfiguration(grantID: host.grantID, tools: ["readFile", "listDirectory"])
        let binding = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in await host.execute(call) }
        addTeardownBlock { await host.revoke(); try FileManager.default.removeItem(at: root) }
        return Fixture(configuration: configuration, binding: binding,
                       catalog: try NativeSubscriptionToolCatalog(configuration: configuration))
    }
    private struct Fixture {
        let configuration: NativeWorkspaceConfiguration
        let binding: NativeWorkspaceRunBinding
        let catalog: NativeSubscriptionToolCatalog
        let scope = NativeSubscriptionVendorScope.claude(session: UUID())
        func ledger() throws -> NativeClaudeWorkspaceCallLedger { try .init(scope: scope, catalog: catalog) }
        func call(id: String = "tool-a", path: String = "a.txt", rpc: Int = 2) throws -> NativeSubscriptionVendorCall {
            let data = try JSONSerialization.data(withJSONObject: ["type": "control_request", "request_id": "control-\(rpc)",
                "request": ["subtype": "mcp_message", "server_name": "fusion", "message": ["jsonrpc": "2.0", "id": rpc,
                    "method": "tools/call", "params": ["name": "readFile", "arguments": ["path": path],
                    "_meta": ["claudecode/toolUseId": id, "progressToken": rpc]]]]])
            return try NativeClaudeWorkspaceCall.decode(data, scope: scope, messageID: .init("message"),
                toolUseID: .init(id), expectedNativeToolName: "readFile", catalog: catalog)
        }
        func reply(_ vendor: NativeSubscriptionVendorCall, success: Bool) async throws -> NativeSubscriptionPreparedReply {
            let args = try JSONDecoder().decode(NativeWorkspaceToolArguments.self, from: vendor.argumentsJSON)
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId,
                toolName: vendor.nativeToolName, arguments: args)
            let result = await binding.handler(call, .unmanaged)
            XCTAssertEqual(result.success, success, "Outcome must come from actual native filesystem work")
            let projection = try NativeSubscriptionToolProjection.make(call: call, result: result,
                configuration: configuration, expectedPublicationFence: binding.publicationFence, strategy: .claudeWholeFileBlocks)
            return try NativeSubscriptionPreparedReply.encode(identity: vendor.identity, projection: projection)
        }
        func admission() -> NativeSubscriptionPublicationAdmission {
            .init(cancellation: .init(fence: binding.publicationFence, deadline: .now.advanced(by: .seconds(20))))
        }
    }
}
