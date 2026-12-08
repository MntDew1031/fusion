import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexRealTextDiagnosticTests: XCTestCase {
    /// Explicit opt-in only. One real subscription request using Fusion's existing
    /// vendor-owned state. Never reads auth files, initiates login, prints account
    /// information or dumps vendor errors/frames. Coordinate app quit before use.
    func testOneControlledRealSubscriptionReply() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CODEX_REAL_TEXT_DIAGNOSTIC"] == "1" else {
            throw XCTSkip("Explicitly coordinated real-account diagnostic is disabled")
        }
        var phase = "prepare"
        var client: NativeCodexAccountClient?
        do {
            let root = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Fusion/Subscriptions/Codex", isDirectory: true)
            let launch = try NativeCodexAccountLaunch.prepare(stateRoot: root)
            let owned = NativeCodexAccountClient(launch: launch); client = owned
            try await owned.prepare()
            phase = "account"
            guard try await owned.readAccount() != nil else {
                print("FUSION_CODEX_DIAGNOSTIC outcome=not-connected phase=account")
                _ = await owned.disconnect(); return XCTFail("Real diagnostic needs existing connected account")
            }
            phase = "catalog"
            let models = try await owned.models()
            guard let model = models.first(where: { $0.model == "gpt-5.6-luna" }) else {
                print("FUSION_CODEX_DIAGNOSTIC outcome=model-unavailable phase=catalog")
                _ = await owned.disconnect(); return XCTFail("Required diagnostic model unavailable")
            }
            phase = "text"
            let expected = "Fusion subscription chat works."
            let transcript = #"[{"role":"user","content":"Reply with exactly: Fusion subscription chat works."}]"#
            var terminalCount = 0
            var exactResponse = true
            for try await event in try await owned.textEvents(model: model.model, transcript: transcript, timeout: .seconds(45)) {
                if case .completed(let text) = event {
                    terminalCount += 1
                    exactResponse = exactResponse && text == expected
                    print(text == expected ? "FUSION_CODEX_DIAGNOSTIC outcome=completed-exact phase=text" : "FUSION_CODEX_DIAGNOSTIC outcome=completed-other-text phase=text")
                }
            }
            let settled = await owned.disconnect()
            XCTAssertEqual(terminalCount, 1, "Expected exactly one terminal outcome")
            XCTAssertTrue(exactResponse, "Expected the exact fixed synthetic reply")
            XCTAssertTrue(settled, "Owned vendor process must drain")
        } catch {
            let code: String
            switch error {
            case NativeCodexTransportError.textProtocolRejected(let label): code = "codex-text-" + label.rawValue
            case NativeCodexTransportError.busy: code = "state-busy"
            case NativeCodexTransportError.remoteFailure: code = "vendor-remote-failure"
            case NativeCodexTransportError.cancelled: code = "cancelled"
            case NativeCodexTransportError.timedOut: code = "timeout"
            case NativeCodexTransportError.capabilityNotAdmitted: code = "capability-denied"
            case NativeCodexTransportError.outputLimit: code = "output-limit"
            case NativeCodexTransportError.malformedFrame: code = "malformed-frame"
            case NativeCodexTransportError.unexpectedResponse: code = "unexpected-response"
            default: code = "other-fixed-failure"
            }
            print("FUSION_CODEX_DIAGNOSTIC outcome=\(code) phase=\(phase)")
            if let client { let settled = await client.disconnect(); XCTAssertTrue(settled, "Owned vendor process must drain") }
            XCTFail("Controlled diagnostic did not complete; see fixed outcome code")
        }
    }
}
