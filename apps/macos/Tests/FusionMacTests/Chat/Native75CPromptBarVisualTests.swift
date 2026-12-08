import SwiftUI
import AppKit
import XCTest
@testable import FusionMac

@MainActor final class Native75CPromptBarVisualTests: XCTestCase {
    func testPromptBarContextControlBeforeAndAfterAtPointOneScale() throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_75C_PROMPT_CAPTURES"],
              DisposableTestRoot.isCapturePath(path, prefix: "fusion-75c-") else {
            throw XCTSkip("Set FUSION_75C_PROMPT_CAPTURES to a private temporary fusion-75c-UUID folder.")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let policy = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .manual),
            purpose: .conversation, requestedOutputOverrideTokens: 2_048)
        let used = 9_828
        let input = used - policy.outputReserve - policy.framingReserve
        let plan = NativeChatContextPlan(checkpoint: nil, retrievedContext: [], history: [],
            retainedSourceMessageIDs: [], omittedSourceMessageIDs: [],
            measurements: NativeChatContextMeasurements(contents: [String(repeating: "x", count: input * 4)]),
            budget: policy.budget)
        let accounting = NativeChatContextAccounting.planned(plan,
            dispatch: .init(requestID: "qa-75c-prompt", providerID: "ollama", modelID: "fixture"),
            capacityPolicy: policy)
        let context = try XCTUnwrap(ChatContextRemainingPresentation(accounting: accounting,
            selectedProvider: .ollama, selectedProviderID: "ollama", selectedModelID: "fixture",
            selectedManualLimit: 32_768, selectedAdvertisedLimit: nil))
        XCTAssertEqual(context.label, "About 70% of the context is left")
        XCTAssertEqual(context.fractionUsed, 0.3, accuracy: 0.000_001)

        for scheme: ColorScheme in [.light, .dark] {
            for before in [true, false] {
                let renderer = ImageRenderer(content: fixturePrompt(context, before: before)
                    .environment(\.colorScheme, scheme))
                renderer.scale = 0.1
                let image = try XCTUnwrap(renderer.cgImage)
                XCTAssertEqual(image.width, 100)
                XCTAssertEqual(image.height, 15)
                let variant = before ? "before" : "after"
                let appearance = scheme == .dark ? "dark" : "light"
                let rep = NSBitmapImageRep(cgImage: image)
                try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(
                    to: root.appendingPathComponent("prompt-\(variant)-\(appearance)-0.1.png"),
                    options: .withoutOverwriting)
            }
        }
    }

    /// The baseline retains the two text rows, the info button and the shared
    /// composer action. The updated branch mounts the production context control.
    private func fixturePrompt(_ context: ChatContextRemainingPresentation, before: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Synthetic question about the project.")
                .frame(maxWidth: .infinity, minHeight: 38, alignment: .topLeading)
            HStack(spacing: Spectrum.Space.xs) {
                Image(systemName: "paperclip").frame(width: Spectrum.Metric.control)
                Text("Approve for me · sample-project")
                if before { Text("Command finished with exit code 0. Project files may have changed.") }
                Spacer()
                if before {
                    Text("Last request · ~\(context.percentLeft)% context left")
                    Image(systemName: "info.circle")
                        .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                } else {
                    ChatComposerContextControl(remaining: context, showDetails: {})
                }
                Text("fixture-model")
                ChatComposerPrimaryAction(isRunning: false, canContinue: false, draftIsEmpty: false,
                    canSend: true, stop: {}, continueResponse: {}, send: {})
            }
            .font(.caption)
        }
        .padding(14)
        .background(Spectrum.composer, in: RoundedRectangle(cornerRadius: Spectrum.Radius.composer))
        .padding(16)
        .frame(width: 1_000, height: 150)
        .background(Spectrum.surface)
    }
}
