#if FUSION_CHATSTORE_69E_QA_PROFILE
import Foundation
import XCTest
@testable import FusionMac

final class NativeChatStore69EQATests: XCTestCase {
    @MainActor func testFixtureSubscriptionModelIsSelectableWithoutAccountOrWorkspaceAuthority() async throws {
        let name = "fusion-chatstore-catalog-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let catalog = NativeCodexSubscriptionStore(chatstoreFixture: ())
        XCTAssertTrue(catalog.isConnected && catalog.hasLoadedModels)
        XCTAssertFalse(catalog.canConnect)
        XCTAssertFalse(catalog.workspaceReadsAvailable)
        let model = try XCTUnwrap(catalog.models.first)
        XCTAssertEqual(catalog.models.map(\.id), [NativeChatStore69EQA.modelID])

        let local = NativeQAProfile.modelStore(endpoint: "http://127.0.0.1:1/v1", defaults: defaults)
        await local.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        try selection.selectProvider(.codex)
        try selection.updateCatalog([.init(id: model.id, displayName: model.displayName)], for: .codex)
        try selection.selectModel(model.id, local: local)
        let configuration = try selection.configuration(local: local)
        XCTAssertEqual(configuration.provider.kind, .codex)
        XCTAssertEqual(configuration.provider.modelId, model.id)
        XCTAssertNil(configuration.apiKey)
        XCTAssertThrowsError(try selection.selectModel("unlisted-fixture", local: local))
    }

    func testFourNamedRoutesProduceOnlyInProcessMarkerReplies() async throws {
        let endpoint = "http://127.0.0.1:1/v1"
        let runtime = NativeChatStore69EQA(endpoint: endpoint)
        for title in ["QA69E Local", "QA69E API", "QA69E Codex", "QA69E Claude"] {
            let configuration = try NativeChatStore69EQA.configuration(title: title, endpoint: endpoint)
            let request = try NativeRuntimeGenerateRequest(prompt: "QA69E marker_1",
                provider: configuration.provider,
                subscriptionConnectionID: configuration.subscriptionConnectionID)
            let prepared = try runtime.prepareRun(for: request, toolHandler: nil,
                subscriptionBinding: nil, workspaceBinding: nil)
            var events: [NativeRuntimeEvent] = []
            for try await event in prepared.events() { events.append(event) }
            let answer = "QA69E ACK \(configuration.provider.kind.rawValue) marker_1"
            XCTAssertEqual(events, [.accepted, .delta(answer),
                .completed(text: answer, finishReason: "stop", usage: nil)])
            let cleanup = await prepared.cleanup(.finish)
            XCTAssertEqual(cleanup, .settled)
            XCTAssertTrue(prepared.acknowledgeCleanup())

            let summaryRequest = try NativeRuntimeGenerateRequest(prompt: "Synthetic summary input",
                provider: configuration.provider, maximumOutputTokens: 1_024,
                inferenceProfile: configuration.provider.kind.isSubscription ? nil : .contextSummary,
                subscriptionConnectionID: configuration.subscriptionConnectionID,
                subscriptionPurpose: configuration.provider.kind.isSubscription ? .summary : nil)
            let summary = try runtime.prepareRun(for: summaryRequest, toolHandler: nil,
                subscriptionBinding: nil, workspaceBinding: nil)
            var summaryEvents: [NativeRuntimeEvent] = []
            for try await event in summary.events() { summaryEvents.append(event) }
            let text = "QA69E SUMMARY \(configuration.provider.kind.rawValue)"
            XCTAssertEqual(summaryEvents, [.accepted, .delta(text),
                .completed(text: text, finishReason: "stop", usage: nil)])
            let summaryCleanup = await summary.cleanup(.finish)
            XCTAssertEqual(summaryCleanup, .settled)
            XCTAssertTrue(summary.acknowledgeCleanup())
        }
    }

    func testUnknownTitleAndCredentialRequestRefuse() throws {
        let endpoint = "http://127.0.0.1:1/v1"
        XCTAssertThrowsError(try NativeChatStore69EQA.configuration(title: "New Chat", endpoint: endpoint))
        let configuration = try NativeChatStore69EQA.configuration(title: "QA69E API", endpoint: endpoint)
        let request = try NativeRuntimeGenerateRequest(prompt: "QA69E marker_1",
            provider: configuration.provider, apiKey: "synthetic-test-key")
        XCTAssertThrowsError(try NativeChatStore69EQA(endpoint: endpoint).prepareRun(for: request,
            toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil))
    }

    func testFixtureToolsRequireNativeHistoryBindingForTheSelectedRoute() throws {
        let endpoint = "http://127.0.0.1:1/v1"
        let runtime = NativeChatStore69EQA(endpoint: endpoint)
        let local = try NativeChatStore69EQA.configuration(title: "QA69E Local", endpoint: endpoint)
        let api = try NativeChatStore69EQA.configuration(title: "QA69E API", endpoint: endpoint)
        for provider in [local.provider, api.provider] {
            for prompt in ["QA69E project", "QA69E interrupt-tool", "QA69E browser"] {
                let request = try NativeRuntimeGenerateRequest(prompt: prompt, provider: provider)
                XCTAssertThrowsError(try runtime.prepareRun(for: request, toolHandler: nil,
                    subscriptionBinding: nil, workspaceBinding: nil)) {
                    XCTAssertEqual($0 as? NativeRuntimeError, .unsafeCapabilities)
                }
            }
        }
    }
}
#endif
