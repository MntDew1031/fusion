import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexRealReadDiagnosticTests: XCTestCase {
    /// Explicit live opt-in: use vendor-owned saved sign-in, synthetic source only,
    /// no login, no credential reads/copy, no raw wire capture. Quit Fusion first.
    func testControlledNativeReadWithSavedSubscription() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CODEX_REAL_READ_DIAGNOSTIC"] == "1" else {
            throw XCTSkip("Explicitly coordinated live synthetic-project diagnostic")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-codex-live-read-" + UUID().uuidString)
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let marker = "Synthetic-read-" + UUID().uuidString
        try Data((marker + "\n").utf8).write(to: project.appendingPathComponent("fixture.txt"))
        let state = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Fusion/Subscriptions/Codex")
        let base = try NativeCodexAccountLaunch.prepare(stateRoot: state, forbiddenRoots: [project])
        do {
            let observation = Observation()
            let launch = NativeCodexAccountLaunch(arguments: base.arguments,
                directory: base.directory, environment: base.environment, lease: base.lease)
            let owner = NativeCodexAccountClient(launch: launch, workspaceFactory: { binding, accepted, delta in
                let client = try NativeCodexWorkspaceClient.accountOwned(binding: binding, onAccepted: accepted, onDelta: delta,
                    capture: { observation.consume($0) })
                return .init(child: client, run: { launch, model, reasoningEffort, prompt, remaining in
                    let result = try await client.runBorrowed(launch: launch, model: model, reasoningEffort: reasoningEffort, prompt: prompt, remaining: remaining)
                    observation.completed(calls: result.calls)
                    return result.text
                })
            })
            do {
                try await owner.prepare()
                guard try await owner.readAccount() != nil else { throw NativeCodexTransportError.capabilityNotAdmitted }
                let models = try await owner.models()
                let model = try XCTUnwrap(models.first { $0.model == "gpt-5.6-luna" })
                let host = try NativeAgentWorkspaceHost(rootURL: project)
                let config = try NativeWorkspaceConfiguration(grantID: host.grantID, tools: ["readFile"], projectName: "Synthetic diagnostic")
                let workspace = try NativeWorkspaceRunBinding(configuration: config) { call, _ in
                    let result = await host.execute(call); observation.native(result.success); return result
                }
                let binding = NativeSubscriptionRunBinding(requestID: UUID().uuidString,
                    subscriptionConnectionID: UUID().uuidString, workspace: workspace,
                    isCurrent: { workspace.publicationFence.authorize(grantID: config.grantId) })
                var final = ""
                for try await event in try await owner.workspaceReadEvents(model: model.model,
                    transcript: "Use fusion_readFile to read fixture.txt in the selected project. Return its exact first line. Do not invent its contents.",
                    binding: binding, timeout: .seconds(45)) {
                    if case .completed(let text) = event { final = text }
                }
                let drained = await owner.disconnect()
                var result = observation.snapshot
                result["exposure"] = "direct-fusion-namespace"; result["finalContainsMarker"] = final.contains(marker)
                result["finalMentionsDisabledHost"] = final.lowercased().contains("host") && final.lowercased().contains("disabled")
                result["drained"] = drained
                try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted])
                    .write(to: root.appendingPathComponent("direct-native.json"))
                print("FUSION_REAL_READ_DIAGNOSTIC mode=direct-native nativeCalls=\(observation.calls) marker=\(final.contains(marker)) drained=\(drained)")
                XCTAssertTrue(drained)
                XCTAssertGreaterThan(observation.calls, 0); XCTAssertTrue(final.contains(marker))
            } catch {
                _ = await owner.disconnect()
                try? JSONSerialization.data(withJSONObject: observation.snapshot, options: [.sortedKeys])
                    .write(to: root.appendingPathComponent("direct-native-failed.json"))
                print("FUSION_REAL_READ_DIAGNOSTIC failed mode=direct-native artifact=\(root.path)")
                throw error
            }
        }
        print("FUSION_REAL_READ_DIAGNOSTIC artifact=\(root.path)")
    }
}

private final class Observation: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data(), nativeCalls = 0, succeeded = 0, terminalCalls = -1
    private var dynamicStarts = 0, callbacks = 0, codeHostDisabled = false
    var calls: Int { lock.withLock { nativeCalls } }
    var snapshot: [String: Any] { lock.withLock {
        ["nativeCalls": nativeCalls, "nativeSuccesses": succeeded, "terminalCalls": terminalCalls,
         "dynamicStarts": dynamicStarts, "callbacks": callbacks, "codeHostDisabledObserved": codeHostDisabled]
    } }
    func native(_ success: Bool) { lock.withLock { nativeCalls += 1; if success { succeeded += 1 } } }
    func completed(calls: Int) { lock.withLock { terminalCalls = calls } }
    func consume(_ data: Data) {
        lock.withLock {
            pending.append(data)
            while let newline = pending.firstIndex(of: 10) {
                let frame = pending.prefix(upTo: newline)
                pending.removeSubrange(...newline)
                // Inspect only fixed categories, never persist a raw frame or text.
                let text = String(decoding: frame, as: UTF8.self)
                if text.contains("code-mode host is disabled") { codeHostDisabled = true }
                guard let object = try? JSONSerialization.jsonObject(with: Data(frame)) as? [String: Any],
                      let method = object["method"] as? String else { continue }
                if method == "item/tool/call" { callbacks += 1 }
                if method == "item/started", let params = object["params"] as? [String: Any],
                   let item = params["item"] as? [String: Any], item["type"] as? String == "dynamicToolCall" { dynamicStarts += 1 }
            }
        }
    }
}
