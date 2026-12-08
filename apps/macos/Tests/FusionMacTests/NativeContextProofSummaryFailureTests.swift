import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class NativeContextProofSummaryFailureTests: XCTestCase {
    func testSummaryContextRejectionWithdrawsCapturedProofWithoutPublishingMemory() async throws {
        let fixture = try await makeFixture()
        let summary = AutomaticMemoryRunProbe(events: [], holdEvents: true)
        let runtime = AutomaticMemoryRuntime(probes: [summary])
        var captured: [NativeModelConfiguration] = []
        let pane = makePane(fixture, runtime: runtime) { configuration in
            captured.append(configuration)
            fixture.proof.revoked = true
            fixture.proof.configuration = fixture.conservative
            return true
        }
        addTeardownBlock { @MainActor in
            pane.cancel(); summary.forceSettlement(); await pane.drain().value
            _ = await fixture.library.drain(threadID: fixture.threadID)
        }
        let before = try await fixture.storage.snapshot(threadID: fixture.threadID)

        pane.draft = "Keep the original prompt"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        await fulfillment(of: [summary.started], timeout: 3)
        guard runtime.prepareCount == 1 else {
            return XCTFail("Expected summary preparation; pane error: \(pane.errorMessage ?? "none")")
        }
        XCTAssertEqual(runtime.preparations.first?.request.inferenceProfile, .contextSummary)
        XCTAssertNil(runtime.preparations.first?.request.contextPolicy)
        summary.releaseFailure(NativeRuntimeError.runtimeFailure(
            code: "provider-context-exceeded", message: "synthetic rejection"))
        await pane.drain().value
        let drained = await fixture.library.drain(threadID: fixture.threadID)
        XCTAssertTrue(drained)

        assertCapturedRoute(captured, fixture: fixture)
        XCTAssertTrue(fixture.proof.revoked)
        XCTAssertEqual(fixture.proof.configuration.contextCapacity?.source, .manualConfigured)
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(
            fixture.proof.configuration.contextCapacity, purpose: .conversation
        ).budget.maximumEstimatedInputTokens, 6_144)
        XCTAssertEqual(runtime.prepareCount, 1, "A rejected summary must not start coding")
        XCTAssertEqual(pane.draft, "Keep the original prompt")
        XCTAssertTrue(fixture.library.contextCheckpoints(for: fixture.threadID).isEmpty)
        let after = try await fixture.storage.snapshot(threadID: fixture.threadID)
        XCTAssertEqual(after, before)
        XCTAssertTrue(pane.errorMessage?.contains("conservative budget") == true,
                      "Observer cancellation must not hide the provider rejection")
    }

    func testStopOrSelectionChangeDuringProofWithdrawalLeavesDurableSourceUntouched() async throws {
        for change in ["stop", "switch"] {
            let fixture = try await makeFixture()
            let summary = AutomaticMemoryRunProbe(events: [], holdEvents: true)
            let runtime = AutomaticMemoryRuntime(probes: [summary])
            let gate = SummaryProofWithdrawalGate()
            var captured: [NativeModelConfiguration] = []
            let pane = makePane(fixture, runtime: runtime) { configuration in
                captured.append(configuration)
                await gate.wait()
                fixture.proof.revoked = true
                if fixture.proof.configuration.provider == configuration.provider {
                    fixture.proof.configuration = fixture.conservative
                }
                return true
            }
            addTeardownBlock { @MainActor in
                await gate.release(); pane.cancel(); summary.forceSettlement(); await pane.drain().value
                _ = await fixture.library.drain(threadID: fixture.threadID)
            }
            let before = try await fixture.storage.snapshot(threadID: fixture.threadID)

            pane.draft = "Keep prompt after \(change)"
            try await eventually { pane.canSend }
            XCTAssertTrue(pane.send())
            await fulfillment(of: [summary.started], timeout: 3)
            guard runtime.prepareCount == 1 else {
                return XCTFail("Expected summary preparation for \(change); pane error: \(pane.errorMessage ?? "none")")
            }
            summary.releaseFailure(NativeRuntimeError.runtimeFailure(
                code: "provider-context-exceeded", message: "synthetic rejection"))
            await fulfillment(of: [gate.entered], timeout: 3)
            if change == "stop" {
                pane.cancel()
            } else {
                let other = NativeLocalModelProvider(kind: .ollama, providerId: "ollama",
                                                     modelId: "other-fixture", baseUrl: "http://127.0.0.1:11434/v1")
                fixture.proof.configuration = NativeModelConfiguration(provider: other)
                pane.select(threadID: fixture.otherThreadID)
            }
            await gate.release()
            await pane.drain().value
            let drained = await fixture.library.drain(threadID: fixture.threadID)
            XCTAssertTrue(drained)

            assertCapturedRoute(captured, fixture: fixture)
            XCTAssertTrue(fixture.proof.revoked)
            XCTAssertEqual(runtime.prepareCount, 1)
            XCTAssertTrue(fixture.library.contextCheckpoints(for: fixture.threadID).isEmpty)
            let after = try await fixture.storage.snapshot(threadID: fixture.threadID)
            XCTAssertEqual(after, before)
            XCTAssertFalse(pane.errorMessage?.contains("conservative budget") == true,
                           "An obsolete summary must not put a rejection on the new selection")
            if change == "switch" {
                XCTAssertEqual(fixture.proof.configuration.provider.kind, .ollama)
            }
        }
    }

    private struct Fixture {
        let storage: NativeChatFolderStore
        let library: NativeChatLibraryService
        let threadID: UUID
        let otherThreadID: UUID
        let original: NativeModelConfiguration
        let conservative: NativeModelConfiguration
        let proof: SummaryProofConfiguration
    }

    private func makeFixture() async throws -> Fixture {
        let provider = NativeLocalModelProvider(kind: .litellm, providerId: "litellm",
                                                modelId: NativeQwenContextNegotiation.modelID,
                                                baseUrl: "http://127.0.0.1:31999/v1")
        let liveProof = try NativeModelContextLiveProof(kind: .litellm, baseURL: provider.baseUrl,
            modelID: provider.modelId, serverObservedInputTokens: 8_192,
            requestedOutputTokens: 8_192, preservedBoundaryMarkers: true)
        let manual = NativeModelContextCapacity(limit: 16_384, provenance: .manual)
        let original = NativeModelConfiguration(provider: provider, apiKey: "synthetic-summary-key",
            contextCapacity: manual.applying(liveProof: liveProof, kind: .litellm,
                                             baseURL: provider.baseUrl, modelID: provider.modelId))
        let conservative = NativeModelConfiguration(provider: provider, apiKey: original.apiKey,
                                                    contextCapacity: manual)
        let proof = SummaryProofConfiguration(original)
        let ownerID = LocalProfileID()
        let root = URL(fileURLWithPath: "/private/tmp/fusion-summary-proof-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let storage = NativeChatFolderStore(rootURL: root, ownerID: ownerID)
        let library = NativeChatLibraryService(ownerID: ownerID, profile: ChatCleanupTestProfile(ownerID),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: ownerID))
        await library.load()
        let thread = try await library.createThread()
        for index in 0..<6 {
            let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
                                           selectionGeneration: UInt64(index + 1),
                                           requestID: "summary-proof-seed-\(index)")
            try library.reserveRun(owner)
            do {
                _ = try await library.beginExecution(
                    prompt: "Question \(index) " + String(repeating: "q", count: 2_500),
                    userMessageID: UUID(), assistantMessageID: UUID(), provider: provider, owner: owner)
                _ = try await library.completeExecution(
                    text: "Answer \(index) " + String(repeating: "a", count: 2_500),
                    finishReason: "stop", usage: nil, owner: owner)
            } catch {
                library.releaseRun(owner)
                throw error
            }
            library.releaseRun(owner)
        }
        let other = try await library.createThread()
        let source = try XCTUnwrap(library.thread(id: thread.id))
        let budget = try NativeChatContextBudgetPolicy.resolve(original.contextCapacity, purpose: .conversation).budget
        let plan = try NativeChatContextPlanner().plan(thread: source, prompt: "fixture prompt",
            checkpoint: nil, retrievedContext: [], budget: budget)
        XCTAssertTrue(try NativeChatContextCoverage(plan: plan, thread: source).hasUncoveredOmissions)
        XCTAssertNotNil(try NativeChatSummaryPrefixPlanner().plan(thread: source, budget: budget))
        return Fixture(storage: storage, library: library, threadID: thread.id, otherThreadID: other.id,
                       original: original, conservative: conservative, proof: proof)
    }

    private func makePane(_ fixture: Fixture, runtime: AutomaticMemoryRuntime,
                          invalidate: @escaping @MainActor (NativeModelConfiguration) async throws -> Bool)
        -> NativeChatPaneStore {
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime,
            provider: fixture.original.provider, configuration: { fixture.proof.configuration },
            invalidateContextProof: invalidate, library: fixture.library,
            contextPlanner: NativeChatContextPlanner())
        pane.select(threadID: fixture.threadID)
        return pane
    }

    private func assertCapturedRoute(_ captured: [NativeModelConfiguration], fixture: Fixture,
                                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(captured.count, 1, file: file, line: line)
        XCTAssertEqual(captured.first?.provider, fixture.original.provider, file: file, line: line)
        XCTAssertEqual(captured.first?.apiKey, fixture.original.apiKey, file: file, line: line)
        XCTAssertEqual(captured.first?.contextCapacity?.source, .liveProven, file: file, line: line)
    }

    private func eventually(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

@Observable
@MainActor
private final class SummaryProofConfiguration {
    var configuration: NativeModelConfiguration
    var revoked = false
    init(_ configuration: NativeModelConfiguration) { self.configuration = configuration }
}

private actor SummaryProofWithdrawalGate {
    nonisolated let entered = XCTestExpectation(description: "proof withdrawal reached held callback")
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered.fulfill()
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}
