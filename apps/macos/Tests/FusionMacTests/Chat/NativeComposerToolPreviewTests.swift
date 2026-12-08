import Foundation
import XCTest
@testable import FusionMac

final class NativeComposerToolPreviewTests: XCTestCase {
    func testComposerSharesActiveRouteToolDefinitionMeasurementWithInspector() throws {
        let mac = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let pane = try String(contentsOf: mac.appendingPathComponent("Sources/FusionMac/Views/ChatPaneView.swift"),
                              encoding: .utf8)
        XCTAssertTrue(pane.contains("toolDefinitions: workspace.composerToolDefinitions"))
        XCTAssertTrue(pane.contains("NativeComposerContextInspector(chat: chat, preview: composerContextPreview)"))
    }

    func testKnownToolSetsUseSerializedDefinitionsAndUnknownReserveIsUnchanged() throws {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
            tools: ["listDirectory", "readFile"])
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration, capability: .reads)
        let codex = NativeCodexWorkspaceToolSpecifications.specifications(catalog: catalog, namespace: "fusion")
        let claude = try NativeClaudeWorkspaceToolSpecifications.wireSpecifications(catalog: catalog)
        let encodedCodex = try JSONSerialization.data(withJSONObject: codex, options: [.sortedKeys]).count
        let encodedClaude = try JSONSerialization.data(withJSONObject: claude, options: [.sortedKeys]).count
        XCTAssertEqual(.serializedBytes(encodedCodex), NativeComposerToolDefinitions.workspace(
            provider: .codex, configuration: configuration, capability: .reads))
        XCTAssertEqual(.serializedBytes(encodedClaude), NativeComposerToolDefinitions.workspace(
            provider: .claude, configuration: configuration, capability: .reads))
        let workspace = NativeComposerToolDefinitions.workspace(provider: .ollama,
            configuration: configuration, capability: nil)
        XCTAssertEqual(workspace, .serializedBytes(754))
        let policy = try NativeChatContextBudgetPolicy.resolve(nil, purpose: .conversation)
        let known = NativeComposerContextPreview(prompt: "hi", attachments: [], history: .init([]),
            policy: policy, toolDefinitions: workspace)
        let unknown = NativeComposerContextPreview(prompt: "hi", attachments: [], history: .init([]),
            policy: policy, toolDefinitions: .unknown)
        XCTAssertEqual(known.toolDefinitionBytes, 754)
        XCTAssertEqual(known.estimatedInput, 190)
        XCTAssertNil(unknown.toolDefinitionBytes)
        XCTAssertEqual(unknown.estimatedInput, 1 + policy.framingReserve)
    }
}
