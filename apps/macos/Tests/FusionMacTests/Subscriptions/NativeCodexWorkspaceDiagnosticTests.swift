import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceDiagnosticTests: XCTestCase {
    func testRefusalDiagnosticsExcludeProviderAndLocalRuntimeFailures() {
        for error in [NativeCodexTransportError.remoteFailure, .usageLimit, .signedOut, .cancelled, .writeFailed, .outputLimit, .timedOut] {
            XCTAssertFalse(NativeCodexProtocol.isRefusal(error))
        }
        for error in [NativeCodexTransportError.malformedFrame, .capabilityNotAdmitted, .unexpectedResponse, .invalidRequest] {
            XCTAssertTrue(NativeCodexProtocol.isRefusal(error))
        }
        XCTAssertTrue(NativeCodexProtocol.isRefusal(NativeSubscriptionToolError.invalidIdentity))
        XCTAssertTrue(NativeCodexProtocol.isRefusal(NativeSubscriptionToolError.invalidResult))
        XCTAssertFalse(NativeCodexProtocol.isRefusal(NativeSubscriptionToolError.stale))
        XCTAssertFalse(NativeCodexProtocol.isRefusal(CancellationError()))
    }

    func testDisplayCountersSaturateWithoutRetainingVendorKeysOrValues() {
        var counts = NativeCodexDisplayCounts()
        for _ in 0..<5000 {
            counts.observe(method: "display/synthetic", object: ["PRIVATE_ENVELOPE": "not retained"],
                params: ["threadId": "thread", "turnId": "turn", "PRIVATE_KEY": "not retained"])
        }
        XCTAssertEqual(counts.ignoredFields, 4096)
        XCTAssertEqual(counts.ignoredEvents, 4096)
        var authority = NativeCodexDisplayCounts()
        authority.observe(method: "approval/future", object: ["id": 1, "PRIVATE": true], params: ["grant": true])
        XCTAssertEqual(authority.ignoredFields, 0)
        XCTAssertEqual(authority.ignoredEvents, 0)
    }

    func testErrorsMapOnlyToClosedLabels() {
        struct PrivateError: LocalizedError, CustomStringConvertible {
            let description = "private-token-path-prompt-and-account"
            var errorDescription: String? { description }
        }

        let toolCases: [(NativeSubscriptionToolError, NativeCodexWorkspaceDiagnostic.Code)] = [
            (.invalidIdentity, .toolIdentity), (.invalidJSON, .toolJSON), (.unsupported, .toolUnsupported),
            (.stale, .toolStale), (.busy, .toolBusy), (.replay, .toolReplay), (.limit, .toolLimit),
            (.invalidResult, .toolResult), (.invalidPhase, .toolPhase), (.terminal, .toolTerminal),
            (.transfer, .toolTransfer)
        ]
        for (error, code) in toolCases {
            XCTAssertEqual(NativeCodexWorkspaceDiagnostic.code(for: error), code)
        }

        let transportCases: [(NativeCodexTransportError, NativeCodexWorkspaceDiagnostic.Code)] = [
            (.unsupportedVersion, .transportVersion), (.capabilityNotAdmitted, .transportCapability),
            (.accountOperationsDisabled, .transportAccountDisabled), (.invalidRequest, .transportRequest),
            (.malformedFrame, .transportFrame), (.oversizedFrame, .transportOversized),
            (.outputLimit, .transportOutput), (.unexpectedResponse, .transportUnexpected),
            (.busy, .transportBusy), (.notStarted, .transportNotStarted), (.launchFailed, .transportLaunch),
            (.writeFailed, .transportWrite), (.timedOut, .transportTimeout), (.cancelled, .transportCancelled),
            (.childExited, .transportChildExited), (.remoteFailure, .transportRemote),
            (.sessionExhausted, .transportSessionExhausted),
            (.textProtocolRejected(.warning), .transportTextProtocol)
        ]
        for (error, code) in transportCases {
            XCTAssertEqual(NativeCodexWorkspaceDiagnostic.code(for: error), code)
        }

        XCTAssertEqual(NativeCodexWorkspaceDiagnostic.code(for: CancellationError()), .cancelled)
        XCTAssertEqual(NativeCodexWorkspaceDiagnostic.code(for: PrivateError()), .other)
        XCTAssertEqual(NativeCodexWorkspaceDiagnostic.code(for: NSError(domain: "private-domain", code: 7,
            userInfo: [NSLocalizedDescriptionKey: "private-token-path-prompt-and-account"])), .other)
    }

    func testAdmissionCountsOnlyFixedCapabilityClasses() throws {
        let configuration = try NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(), tools: NativeWorkspaceToolLimits.toolNames,
            projectName: "PRIVATE PROJECT")
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration, capability: .reviewedCommands)

        XCTAssertEqual(
            NativeCodexWorkspaceDiagnostic.admission(
                configuration: configuration, catalog: catalog),
            .init(capability: .reviewedCommands,
                  configuredReads: 4, configuredMutations: 5, configuredCommands: 1,
                  admittedReads: 4, admittedMutations: 5, admittedCommands: 1)
        )

        let reduced = try NativeSubscriptionToolCatalog(configuration: configuration, capability: .reads)
        XCTAssertEqual(
            NativeCodexWorkspaceDiagnostic.admission(
                configuration: configuration, catalog: reduced),
            .init(capability: .reads,
                  configuredReads: 4, configuredMutations: 5, configuredCommands: 1,
                  admittedReads: 4, admittedMutations: 0, admittedCommands: 0)
        )
    }

    func testEventShapeCollapsesUntrustedMethodAndItemValues() throws {
        let unknownMethod = try JSONSerialization.data(withJSONObject: [
            "method": "PRIVATE METHOD",
            "params": ["item": ["type": "PRIVATE TYPE", "text": "PRIVATE CONTENT"]]
        ])
        XCTAssertEqual(NativeCodexWorkspaceDiagnostic.eventShape(unknownMethod),
                       .init(method: "unknown", item: .missing))

        let unknownItem = try JSONSerialization.data(withJSONObject: [
            "method": "item/started",
            "params": ["item": ["type": "PRIVATE TYPE", "arguments": ["PRIVATE": "PRIVATE"]]]
        ])
        XCTAssertEqual(NativeCodexWorkspaceDiagnostic.eventShape(unknownItem),
                       .init(method: "item/started", item: .unknown))

        let toolItem = try JSONSerialization.data(withJSONObject: [
            "method": "item/completed",
            "params": ["item": ["type": "dynamicToolCall", "arguments": ["PRIVATE": "PRIVATE"]]]
        ])
        XCTAssertEqual(NativeCodexWorkspaceDiagnostic.eventShape(toolItem),
                       .init(method: "item/completed", item: .dynamicToolCall))
        XCTAssertEqual(NativeCodexWorkspaceDiagnostic.eventShape(Data("not json".utf8)),
                       .init(method: "unknown", item: .missing))
    }

    func testProviderErrorCodeUsesOnlyExpandedPinnedCategories() {
        let failure: [String: Any] = ["message": "fixture-private-message"]
        let cases: [(Any, String)] = [
            ("unauthorized", "unauthorized"),
            (["responseStreamDisconnected": ["httpStatusCode": 502]], "responseStreamDisconnected"),
            (["responseStreamDisconnected": "fixture-private-method"], "transport-remote"),
            (["responseStreamDisconnected": ["httpStatusCode": true]], "transport-remote"),
            (["responseStreamDisconnected": ["httpStatusCode": 65_536]], "transport-remote"),
            (["responseStreamDisconnected": ["httpStatusCode": "fixture-private-method"]], "transport-remote"),
            (["activeTurnNotSteerable": ["turnKind": "review"]], "activeTurnNotSteerable"),
            (["activeTurnNotSteerable": [:]], "transport-remote"),
            (["fixture-private-method": [:]], "transport-remote"),
            ("fixture-private-label", "transport-remote"),
            (NSNull(), "transport-remote")
        ]
        for (value, expected) in cases {
            let payload = failure.merging(["codexErrorInfo": value]) { _, new in new }
            XCTAssertEqual(NativeCodexWorkspaceDiagnostic.providerErrorCode(payload), expected)
        }
    }

    func testStageAndTerminalValuesContainOnlyFixedLabelsAndCounts() {
        XCTAssertEqual(NativeCodexWorkspaceDiagnostic.Stage.ingressReserve.rawValue, "ingress-reserve")
        XCTAssertEqual(NativeCodexWorkspaceDiagnostic.Stage.toolReserve.rawValue, "tool-reserve")
        XCTAssertEqual(NativeCodexWorkspaceDiagnostic.Stage.eventReceive.rawValue, "event-receive")
        XCTAssertEqual(NativeCodexWorkspaceDiagnostic.Stage.toolSubmit.rawValue, "tool-submit")
        XCTAssertEqual(NativeCodexWorkspaceDiagnostic.Terminal(calls: 0, compactions: 1),
                       .init(calls: 0, compactions: 1))
    }
}
