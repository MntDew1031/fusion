import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Covers routing the context planner through the durable local send: the local
/// path must plan and publish accounting, the subscription path must be
/// untouched, and a send that works today must keep working byte for byte.
@MainActor
final class NativeChatContextPlanningIntegrationTests: XCTestCase {

    func testLocalSendPlansContextAndPublishesAccounting() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm)
        pane.draft = "Continue"

        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }

        let accounting = try XCTUnwrap(pane.contextAccounting)
        XCTAssertNil(accounting.unplanned, "a local send must be planned")
        XCTAssertEqual(accounting.budget, try NativeChatContextBudgetPolicy.resolve(nil, purpose: .conversation).budget)
        let measurements = try XCTUnwrap(accounting.measurements)
        XCTAssertGreaterThan(measurements.exactUTF8Bytes, 0)
        XCTAssertEqual(measurements.tokenEstimateMethod, .utf8BytesCeilingDividedByFour)
        XCTAssertEqual(accounting.retainedSourceMessageCount, 2, "both durable messages fit")
        XCTAssertEqual(accounting.omittedSourceMessageCount, 0)
        XCTAssertFalse(accounting.omittedHistory)
        XCTAssertFalse(accounting.usedCheckpoint, "nothing mints checkpoints yet")
        XCTAssertEqual(accounting.retrievedContextCount, 0)
        XCTAssertFalse(accounting.grantsToolAuthority)
        let recorded = await fixture.runtime.requests
        let request = try XCTUnwrap(recorded.first)
        let resolution = try XCTUnwrap(accounting.capacityPolicy)
        XCTAssertEqual(request.contextPolicy, try NativeRuntimeContextPolicy(resolution: resolution))
        XCTAssertEqual(request.contextPolicy?.outputReserveTokens, request.maximumOutputTokens)
        XCTAssertNil(request.expandedFrameAuthorization,
                     "fallback capacity must not widen the authenticated wire envelope")
    }

    func testOnlyExactLiveProofPublishesExpandedRuntimeContextPolicy() async throws {
        let fixture = try makeFixture()
        let baseURL = "http://127.0.0.1:9999/v1"
        let modelID = "fixture-model"
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: baseURL,
            modelID: modelID,
            serverObservedInputTokens: 122_068,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let capacity = NativeModelContextCapacity(limit: 130_260, provenance: .manual).applying(
            liveProof: proof,
            kind: .litellm,
            baseURL: baseURL,
            modelID: modelID
        )
        let pane = try await makePane(fixture, kind: .litellm, capacity: capacity)
        pane.draft = "Continue"

        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }

        let recorded = await fixture.runtime.requests
        let request = try XCTUnwrap(recorded.first)
        let resolution = try XCTUnwrap(pane.contextAccounting?.capacityPolicy)
        XCTAssertEqual(resolution.capacity.source, .liveProven)
        XCTAssertGreaterThan(
            resolution.budget.maximumUTF8Bytes,
            NativeChatContextBudget.nativeDefault.maximumUTF8Bytes
        )
        XCTAssertEqual(
            request.contextPolicy,
            try NativeRuntimeContextPolicy(resolution: resolution)
        )
        XCTAssertNotNil(request.expandedFrameAuthorization)
    }

    func testLiveProvenWidePromptPersistsExactlyAndReloads() async throws {
        let scratch = try ProjectDirectoryFixture()
        defer { try? scratch.remove() }
        let fixture = try makeFixture(root: scratch.root)
        let seededStore = NativeChatFolderStore(rootURL: scratch.root, ownerID: fixture.ownerID)
        let thread = fixture.initialThread
        _ = try await seededStore.create(metadata: .init(ownerID: fixture.ownerID, thread: thread),
            initialRecords: [.init(messages: thread.messages, updatedAtMilliseconds: thread.updatedAtMilliseconds)])

        let baseURL = "http://127.0.0.1:9999/v1"
        let modelID = "fixture-model"
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: baseURL,
            modelID: modelID,
            serverObservedInputTokens: 122_068,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let capacity = NativeModelContextCapacity(limit: 130_260, provenance: .manual).applying(
            liveProof: proof, kind: .litellm, baseURL: baseURL, modelID: modelID
        )
        let pane = try await makePane(fixture, kind: .litellm, capacity: capacity)
        let prompt = "begin|" + String(repeating: "x", count: 48_000) + "|end"
        pane.draft = prompt
        try await settle { pane.canSend }

        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }

        let recorded = await fixture.runtime.requests
        let request = try XCTUnwrap(recorded.first)
        XCTAssertEqual(Data(request.prompt.utf8), Data(prompt.utf8))
        let stored = try await fixture.storage.load(ownerID: fixture.ownerID)
        XCTAssertEqual(stored.threads.first?.messages.suffix(2).first?.content, prompt)

        let relaunched = NativeChatLibraryService(ownerID: fixture.ownerID, profile: fixture.profile, storage: fixture.storage)
        await relaunched.load()
        try await relaunched.hydrateFolderThread(fixture.threadID)
        XCTAssertEqual(
            relaunched.thread(id: fixture.threadID)?.messages.suffix(2).first?.content,
            prompt
        )
    }

    /// Milestone requirement: with no checkpoint and no retrieved memory the
    /// local path must send exactly the bytes it sends today.
    func testPlannedLocalHistoryIsByteIdenticalToTheProjector() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm)
        let thread = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        let expected = try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: nil, prompt: "Continue")
        pane.draft = "Continue"

        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }

        let recorded = await fixture.runtime.requests
        let request = try XCTUnwrap(recorded.first)
        XCTAssertEqual(request.history.count, expected.count)
        for (sent, projected) in zip(request.history, expected) {
            XCTAssertEqual(sent.role, projected.role)
            XCTAssertEqual(Data(sent.content.utf8), Data(projected.content.utf8),
                           "planned history must match the projector byte for byte")
        }
    }

    /// The subscription lane is secondary and must not change because of local
    /// context work: it keeps using the projector and reports no plan.
    func testSubscriptionSendIsNotPlannedAndKeepsProjectorHistory() async throws {
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let fixture = try makeFixture()
            let pane = try await makePane(fixture, kind: kind)
            let thread = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
            let expected = try NativeChatRequestHistoryProjector.history(
                from: thread, excludingPromptMessageID: nil, prompt: "Continue")
            pane.draft = "Continue"

            XCTAssertTrue(pane.send(), pane.errorMessage ?? "Subscription send was refused")
            try await settle { pane.state == .idle }

            let accounting = try XCTUnwrap(pane.contextAccounting)
            XCTAssertEqual(accounting.unplanned, .subscriptionProvider)
            XCTAssertNil(accounting.measurements)
            let recorded = await fixture.runtime.requests
            let request = try XCTUnwrap(recorded.first)
            XCTAssertEqual(request.history.map(\.content), expected.map(\.content))
            XCTAssertNil(request.contextPolicy)
        }
    }

    /// A planner that cannot account for the projection must not break a send
    /// that works today. The exact existing history goes out and the fallback is
    /// recorded rather than hidden.
    func testProjectionMismatchFallsBackToTodaysExactHistory() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm,
                                      planner: RefusingPlanner(error: .projectionMismatch))
        let thread = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        let expected = try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: nil, prompt: "Continue")
        pane.draft = "Continue"

        XCTAssertTrue(pane.send(), "an accounting disagreement must not fail the send")
        try await settle { pane.state == .idle }

        let accounting = try XCTUnwrap(pane.contextAccounting)
        XCTAssertEqual(accounting.unplanned, .projectionMismatch)
        let recorded = await fixture.runtime.requests
        let request = try XCTUnwrap(recorded.first)
        XCTAssertEqual(request.history.map(\.content), expected.map(\.content))
        let resolution = try XCTUnwrap(accounting.capacityPolicy)
        XCTAssertEqual(request.contextPolicy, try NativeRuntimeContextPolicy(resolution: resolution))
        XCTAssertNil(request.expandedFrameAuthorization)
    }

    /// Any other planner refusal is a real refusal: it must surface to the user
    /// rather than silently sending more context than the planner admitted.
    func testOtherPlannerRefusalsFailTheSendVisibly() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm,
                                      planner: RefusingPlanner(error: .contextTooLarge))
        pane.draft = "Continue"

        XCTAssertFalse(pane.send())

        XCTAssertEqual(pane.state, .failed)
        XCTAssertNotNil(pane.errorMessage)
        let requests = await fixture.runtime.requests
        XCTAssertTrue(requests.isEmpty, "a refused plan must never reach the runtime")
        XCTAssertNil(pane.contextAccounting, "a refused send publishes no accounting")
    }

    func testAccountingIsClearedWhenTheSelectedThreadChanges() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm)
        pane.draft = "Continue"
        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }
        XCTAssertNotNil(pane.contextAccounting)

        pane.select(threadID: nil)

        XCTAssertNil(pane.contextAccounting,
                     "accounting describes one conversation and must not follow another")
    }

    /// A failed send must not leave the previous send's numbers on screen beside
    /// an error they have nothing to do with.
    func testAFailedSendClearsTheAccountingOfTheSendBeforeIt() async throws {
        let fixture = try makeFixture()
        let refusing = SwitchablePlanner()
        let pane = try await makePane(fixture, kind: .litellm, planner: refusing)
        pane.draft = "Continue"
        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }
        XCTAssertNotNil(pane.contextAccounting)

        await refusing.refuse(with: .contextTooLarge)
        pane.draft = "Continue again"
        XCTAssertFalse(pane.send())

        XCTAssertEqual(pane.state, .failed)
        XCTAssertNil(pane.contextAccounting,
                     "a refused send must not keep publishing the previous send's accounting")
    }

    func testImmediateCancellationBeforeRuntimeDispatchDoesNotPublishAccounting() async throws {
        let fixture = try makeFixture()
        await fixture.runtime.holdEventsUntilReleased()
        let pane = try await makePane(fixture, kind: .litellm)
        pane.draft = "Continue"

        XCTAssertTrue(pane.send())
        let request = await fixture.runtime.waitForFirstRequest()
        pane.cancel()
        await fixture.runtime.waitForCancellation(of: request.requestID)

        XCTAssertNil(pane.contextAccounting,
                     "a send canceled before runtime events should not publish accounting")
        // This test never releases, so unpark the held stream rather than
        // leaving a checked continuation suspended for the process lifetime.
        await fixture.runtime.drainForTeardown()
    }

    func testEarlyRuntimeDispatchFailureDoesNotLeakAccounting() async throws {
        let fixture = try makeFixture()
        await fixture.runtime.holdEventsUntilReleased(throwing: NativeRuntimeError.runtimeFailure(
            code: "spark-test", message: "forced pre-dispatch failure"
        ))
        let pane = try await makePane(fixture, kind: .litellm)
        pane.draft = "Continue"

        XCTAssertTrue(pane.send())
        let request = await fixture.runtime.waitForFirstRequest()
        await fixture.runtime.releaseHeldEvents()
        await fixture.runtime.waitForCompletion(of: request.requestID)

        XCTAssertNil(pane.contextAccounting,
                     "a send that fails before first runtime event must not keep provisional accounting")
    }

    /// Several paths change the selection WITHOUT going through
    /// `select(threadID:)` — committing a branch assigns `selectedThreadID`
    /// directly, and so do `refreshFromLibrary` and `invalidateForDeletion`.
    /// Clearing therefore has to live where the selection actually changes. This
    /// drives `invalidateForDeletion`, so moving the clear into the body of
    /// `select(threadID:)` would fail here rather than pass silently.
    func testAccountingDoesNotSurviveASelectionChangeMadeOutsideSelect() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm)
        pane.draft = "Continue"
        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }
        XCTAssertNotNil(pane.contextAccounting)

        await pane.invalidateForDeletion(threadID: fixture.threadID).value

        XCTAssertNil(pane.selectedThreadID, "the selection really did change")
        XCTAssertNil(pane.contextAccounting)
    }

    /// A send that never happens must not leave the previous send's numbers on
    /// screen next to an unrelated failure. Configuration failure returns before
    /// `sendDurably` is ever entered, so the clearing cannot live only there.
    func testConfigurationFailureClearsAccountingFromTheSendBeforeIt() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm, observingConfigurationFailure: true)
        pane.draft = "Continue"
        XCTAssertTrue(pane.send())
        try await settle { pane.state == NativeChatPaneStore.State.idle }
        XCTAssertNotNil(pane.contextAccounting)

        fixture.configurationShouldFail.value = true
        pane.draft = "Continue again"

        XCTAssertFalse(pane.send())
        XCTAssertEqual(pane.state, NativeChatPaneStore.State.failed)
        XCTAssertNil(pane.contextAccounting,
                     "a send that never reached the planner must not keep earlier accounting")
    }

    /// Cancelling mid-stream, after partial output has already been presented,
    /// must clear accounting: there is no completed answer for it to explain.
    func testCancellationAfterPartialOutputClearsAccounting() async throws {
        let fixture = try makeFixture()
        await fixture.runtime.holdAfterFirstDelta()
        let pane = try await makePane(fixture, kind: .litellm)
        pane.draft = "Continue"

        XCTAssertTrue(pane.send())
        try await settle { !pane.streamingResponse.isEmpty }
        XCTAssertNotNil(pane.contextAccounting, "the run really did dispatch and publish")

        pane.cancel()

        XCTAssertNil(pane.contextAccounting,
                     "a cancelled run's context must not be presented as explaining an answer")
        await fixture.runtime.drainForTeardown()
    }

    /// A runtime failure arriving after the first event must clear the accounting
    /// that first event published.
    func testRuntimeFailureAfterFirstEventClearsPublishedAccounting() async throws {
        let fixture = try makeFixture()
        await fixture.runtime.failAfterFirstDelta(
            NativeRuntimeError.runtimeFailure(code: "spark", message: "failed mid-stream"))
        let pane = try await makePane(fixture, kind: .litellm)
        pane.draft = "Continue"

        XCTAssertTrue(pane.send())
        try await settle { pane.state == .failed }

        XCTAssertNil(pane.contextAccounting,
                     "a failed run must not leave context numbers explaining a missing answer")
    }

    func testRuntimeCancellationAfterPublishedDeltaClearsAccounting() async throws {
        try await assertRuntimeCancellationClearsAccounting(NativeRuntimeError.cancelled)
    }

    func testCancellationErrorAfterPublishedDeltaClearsAccounting() async throws {
        try await assertRuntimeCancellationClearsAccounting(CancellationError())
    }

    private func assertRuntimeCancellationClearsAccounting(_ error: Error) async throws {
        let fixture = try makeFixture()
        await fixture.runtime.holdAfterFirstDelta(endingWith: error)
        let pane = try await makePane(fixture, kind: .litellm)
        pane.draft = "Continue"
        XCTAssertTrue(pane.send())
        try await settle { !pane.streamingResponse.isEmpty }
        XCTAssertNotNil(pane.contextAccounting, "first prove that this run published accounting")

        // No pane.cancel(): the runtime itself reports cancellation while the
        // pane is still running, bypassing the .cancelling presentation state.
        await fixture.runtime.releaseHeldEvents()
        try await settle { pane.state == .failed }
        XCTAssertEqual(pane.errorMessage, ChatSavedFailurePresentation.stoppedBeforeFinishing)
        XCTAssertNil(pane.contextAccounting, "runtime interruption must clear the published numbers")
    }

    /// The fallback assertion is only meaningful if a successful plan would have
    /// produced DIFFERENT bytes. On the default path planner and projector agree
    /// exactly, so a stub that succeeds with its own distinct history is needed to
    /// tell "fell back to the projector" from "the plan happened to match".
    func testAPlannedSendUsesThePlannerHistoryNotTheProjector() async throws {
        let fixture = try makeFixture()
        let distinctive = "planner-supplied history"
        let pane = try await makePane(fixture, kind: .litellm,
                                     planner: SubstitutingPlanner(content: distinctive))
        let thread = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        let projected = try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: nil, prompt: "Continue"
        )
        pane.draft = "Continue"

        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }

        let recorded = await fixture.runtime.requests
        let request = try XCTUnwrap(recorded.first)
        XCTAssertEqual(request.history.map(\.content), [distinctive] + projected.map(\.content),
                       "a successful plan's history must be what is dispatched")
    }

    /// The discriminating half: the same stub, now refusing with
    /// `.projectionMismatch`. Its distinctive history must NOT appear; the exact
    /// legacy projected history must go out instead.
    func testProjectionMismatchSendsLegacyProjectedHistoryNotThePlannerHistory() async throws {
        let fixture = try makeFixture()
        let distinctive = "planner-supplied history"
        let pane = try await makePane(
            fixture, kind: .litellm,
            planner: SubstitutingPlanner(content: distinctive, refuseWith: .projectionMismatch))
        let thread = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        let expected = try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: nil, prompt: "Continue")
        pane.draft = "Continue"

        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }

        let recorded = await fixture.runtime.requests
        let request = try XCTUnwrap(recorded.first)
        XCTAssertEqual(request.history.map(\.content), expected.map(\.content),
                       "the fallback must send the legacy projection")
        XCTAssertFalse(request.history.contains { $0.content == distinctive },
                       "the refusing planner's own history must never be dispatched")
        let accounting = try XCTUnwrap(pane.contextAccounting)
        XCTAssertEqual(accounting.unplanned, .projectionMismatch)
    }

    /// A late event from a cancelled run must not republish its accounting.
    ///
    /// The earlier version of this test proved nothing: its fixture only called
    /// `finish()` after release, so no event ever arrived after the cancel and the
    /// producer never attempted another event. This one attempts a delta and a
    /// completion after cancellation and checks the observable accounting state.
    /// Task cancellation may stop consumption before the publication guard; this
    /// test does not establish that the guard itself is the suppression mechanism.
    func testALateEventFromACancelledRunDoesNotRepublishAccounting() async throws {
        let fixture = try makeFixture()
        await fixture.runtime.holdThenDeliverMoreAfterRelease()
        let pane = try await makePane(fixture, kind: .litellm)
        pane.draft = "Continue"
        XCTAssertTrue(pane.send())
        try await settle { !pane.streamingResponse.isEmpty }
        XCTAssertNotNil(pane.contextAccounting, "the run dispatched and published")
        let request = await fixture.runtime.waitForFirstRequest()

        pane.cancel()
        XCTAssertNil(pane.contextAccounting)
        await fixture.runtime.releaseHeldEvents()
        await fixture.runtime.waitForCompletion(of: request.requestID)

        XCTAssertNil(pane.contextAccounting,
                     "events delivered after cancellation must not republish accounting")
    }

    /// Accounting must report the budget the plan was actually built against, not
    /// an assumed default. Exercised with a deliberately non-default budget.
    func testAccountingReportsTheNonDefaultBudgetThePlanUsed() async throws {
        let fixture = try makeFixture()
        let unusual = try NativeChatContextBudget(
            maximumHistoryMessages: 7,
            maximumUTF8Bytes: 4_096,
            maximumUTF16Units: 4_096,
            maximumEstimatedInputTokens: 1_024)
        XCTAssertNotEqual(unusual, .nativeDefault, "the fixture must not be the default budget")
        let pane = try await makePane(
            fixture, kind: .litellm,
            planner: SubstitutingPlanner(content: "planned", reportedBudget: unusual))
        pane.draft = "Continue"

        XCTAssertTrue(pane.send())
        try await settle { pane.state == NativeChatPaneStore.State.idle }

        let accounting = try XCTUnwrap(pane.contextAccounting)
        XCTAssertEqual(accounting.budget, unusual,
                       "accounting must state the budget actually used, not .nativeDefault")
    }

    /// Accounting must say which request, provider and model it describes, since
    /// nothing tells the pane that the selected provider changed.
    func testAccountingIdentifiesTheDispatchedRequestProviderAndModel() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm)
        pane.draft = "Continue"

        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }

        let recorded = await fixture.runtime.requests
        let request = try XCTUnwrap(recorded.first)
        let dispatch = try XCTUnwrap(pane.contextAccounting).dispatch
        XCTAssertEqual(dispatch.requestID, request.requestID)
        XCTAssertEqual(dispatch.providerID, NativeLocalProviderKind.litellm.rawValue)
        XCTAssertEqual(dispatch.modelID, "fixture-model")
    }

    // MARK: - Fixture




    /// Lets a test flip the pane's configuration closure into failing after a
    /// successful send, which is the only way to reach `send()`'s early
    /// configuration-failure return.
    func testLocalConversationAndRetryUseLargerOutputAndSameReducedInputBudget() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm)
        pane.draft = "Continue"
        XCTAssertTrue(pane.send())
        // Idle precedes producer join and cleanup; retry requires released ownership.
        try await settle { pane.state == .idle && pane.canRetryLastResponse }
        let confirmation = try XCTUnwrap(pane.makeRetryConfirmation())
        XCTAssertTrue(pane.confirmBranch(confirmation))
        try await settle { pane.selectedThreadID != fixture.threadID && pane.state == .idle }
        let requests = await fixture.runtime.requests
        XCTAssertEqual(requests.count, 2)
        let policy = try NativeChatContextBudgetPolicy.resolve(nil, purpose: .conversation)
        for request in requests {
            XCTAssertEqual(request.maximumOutputTokens, 8192)
            XCTAssertEqual(request.contextPolicy, try NativeRuntimeContextPolicy(resolution: policy))
            XCTAssertNil(request.expandedFrameAuthorization)
            XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: request.history,
                prompt: request.prompt, budget: policy.budget))
        }
        XCTAssertEqual(pane.contextAccounting?.capacityPolicy, policy)
    }

    func testSmallLocalCapacityConstrainsNormalAndRetryOutput() async throws {
        let fixture = try makeFixture()
        let capacity = NativeModelContextCapacity(limit: 1000, provenance: .manual)
        let policy = try NativeChatContextBudgetPolicy.resolve(capacity)
        let pane = try await makePane(fixture, kind: .litellm, capacity: capacity)
        pane.draft = "Continue"
        XCTAssertTrue(pane.send())
        // Idle precedes producer join and cleanup; retry requires released ownership.
        try await settle { pane.state == .idle && pane.canRetryLastResponse }
        XCTAssertEqual(pane.contextAccounting?.capacityPolicy, policy)
        let confirmation = try XCTUnwrap(pane.makeRetryConfirmation())
        XCTAssertTrue(pane.confirmBranch(confirmation))
        try await settle { pane.selectedThreadID != fixture.threadID && pane.state == .idle }
        let requests = await fixture.runtime.requests
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertEqual(request.maximumOutputTokens, 256)
            XCTAssertEqual(request.contextPolicy, try NativeRuntimeContextPolicy(resolution: policy))
            XCTAssertNil(request.expandedFrameAuthorization)
            XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: request.history,
                prompt: request.prompt, budget: policy.budget))
        }
        XCTAssertEqual(pane.contextAccounting?.capacityPolicy, policy)
    }

    func testSmallCapacityRejectsOversizedPromptBeforeDispatchAndPreservesDraft() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm,
            capacity: .init(limit: 1000, provenance: .advertised))
        let prompt = String(repeating: "x", count: 2500)
        pane.draft = prompt
        XCTAssertFalse(pane.send())
        XCTAssertEqual(pane.draft, prompt)
        XCTAssertNil(pane.contextAccounting)
        let requests = await fixture.runtime.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(fixture.library.thread(id: fixture.threadID)?.messages.count, 2)
    }

    func testProjectionMismatchCannotBypassSmallCapacity() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm,
            planner: RefusingPlanner(error: .projectionMismatch),
            capacity: .init(limit: 1000, provenance: .manual))
        pane.draft = String(repeating: "x", count: 2500)
        XCTAssertFalse(pane.send())
        let requests = await fixture.runtime.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertNil(pane.contextAccounting)
    }

    func testFittingProjectionMismatchKeepsResolvedOutputReserve() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm,
            planner: RefusingPlanner(error: .projectionMismatch),
            capacity: .init(limit: 1000, provenance: .manual))
        pane.draft = "Continue"
        XCTAssertTrue(pane.send())
        try await settle { pane.state == .idle }
        let requests = await fixture.runtime.requests
        XCTAssertEqual(try XCTUnwrap(requests.first).maximumOutputTokens, 256)
        let resolution = try XCTUnwrap(pane.contextAccounting?.capacityPolicy)
        XCTAssertEqual(try XCTUnwrap(requests.first).contextPolicy,
                       try NativeRuntimeContextPolicy(resolution: resolution))
        XCTAssertNil(try XCTUnwrap(requests.first).expandedFrameAuthorization)
        XCTAssertEqual(pane.contextAccounting?.unplanned, .projectionMismatch)
        XCTAssertEqual(pane.contextAccounting?.capacityPolicy?.capacity.limit, 1000)
    }

    func testPlannerOutputCannotExceedCapturedModelBudget() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm,
            planner: SubstitutingPlanner(content: String(repeating: "x", count: 2500)),
            capacity: .init(limit: 1000, provenance: .manual))
        pane.draft = "Continue"
        XCTAssertFalse(pane.send())
        let requests = await fixture.runtime.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(pane.draft, "Continue")
    }

    func testInvalidExplicitLocalCapacityCannotDispatch() async throws {
        let fixture = try makeFixture()
        let pane = try await makePane(fixture, kind: .litellm,
            capacity: .init(limit: Int.max, provenance: .manual))
        pane.draft = "Continue"
        XCTAssertFalse(pane.send())
        let requests = await fixture.runtime.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(pane.draft, "Continue")
    }

    func testSubscriptionIgnoresLocalCapacityAndKeepsOutputDefault() async throws {
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let fixture = try makeFixture()
            let pane = try await makePane(fixture, kind: kind,
                capacity: .init(limit: 1000, provenance: .manual))
            pane.draft = "Continue"
            XCTAssertTrue(pane.send(), pane.errorMessage ?? "Subscription send was refused")
            try await settle { pane.state == .idle }
            let requests = await fixture.runtime.requests
            XCTAssertEqual(try XCTUnwrap(requests.first).maximumOutputTokens, 2048)
            XCTAssertNil(try XCTUnwrap(requests.first).contextPolicy)
            XCTAssertNil(pane.contextAccounting?.capacityPolicy)
        }
    }

    private final class FailureSwitch: @unchecked Sendable {
        var value = false
    }

    private struct Fixture {
        let ownerID: LocalProfileID
        let library: NativeChatLibraryService
        let runtime: PlanningRuntime
        let threadID: UUID
        let initialThread: NativeChatThreadRecord
        let storage: any NativeChatThreadStoring
        let profile: ChatCleanupTestProfile
        let configurationShouldFail = FailureSwitch()
    }

    private func makeFixture(root: URL? = nil) throws -> Fixture {
        let threadID = UUID()
        let user = try NativeChatMessageRecord(role: .user, content: "Begin the example.",
                                               createdAt: Date(timeIntervalSince1970: 0.001))
        let assistant = try NativeChatMessageRecord(role: .assistant, content: "An earlier answer.",
                                                    createdAt: Date(timeIntervalSince1970: 0.002))
        let thread = try NativeChatThreadRecord(
            id: threadID, revision: 3, title: "Planning fixture", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 3, messages: [user, assistant])
        let document = try NativeChatLibraryDocument(ownerID: LocalProfileID(), generation: 3, threads: [thread])
        let profile = ChatCleanupTestProfile(document.ownerID)
        let storage: any NativeChatThreadStoring
        if let root { storage = NativeChatFolderThreadStorage(rootURL: root, owner: document.ownerID) }
        else { storage = NativeChatThreadMemoryStorage(document: document) }
        return Fixture(ownerID: document.ownerID,
                       library: NativeChatLibraryService(ownerID: document.ownerID, profile: profile, storage: storage),
                       runtime: PlanningRuntime(), threadID: threadID, initialThread: thread, storage: storage, profile: profile)
    }

    private func makePane(
        _ fixture: Fixture,
        kind: NativeLocalProviderKind,
        planner: (any NativeChatContextPlanning)? = nil,
        observingConfigurationFailure: Bool = false,
        capacity: NativeModelContextCapacity? = nil
    ) async throws -> NativeChatPaneStore {
        await fixture.library.load()
        let connectionID = kind.isSubscription ? UUID().uuidString : nil
        let provider = NativeLocalModelProvider(
            kind: kind, providerId: kind.rawValue, modelId: kind == .claude ? "default" : "fixture-model",
            baseUrl: kind.isSubscription ? "" : "http://127.0.0.1:9999/v1")
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: fixture.runtime, provider: provider,
            configuration: {
                if observingConfigurationFailure, fixture.configurationShouldFail.value {
                    throw NativeChatLibraryServiceError.threadNotFound
                }
                return NativeModelConfiguration(
                    provider: provider,
                    subscriptionConnectionID: connectionID,
                    contextCapacity: capacity)
            },
            library: fixture.library,
            contextPlanner: planner ?? NativeChatContextPlanner())
        pane.select(threadID: fixture.threadID)
        return pane
    }

    private func settle(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Refuses every plan with one exact error, so the send path's handling of each
/// refusal class can be observed separately.
private struct RefusingPlanner: NativeChatContextPlanning {
    let error: NativeChatContextPlanningError
    func plan(
        thread: NativeChatThreadRecord,
        excludingPromptMessageID: UUID?,
        prompt: String,
        checkpoint: NativeChatContextCheckpoint?,
        retrievedContext: [NativeChatRetrievedContext],
        budget: NativeChatContextBudget
    ) throws -> NativeChatContextPlan {
        throw error
    }
}

/// Plans normally until told to refuse, so one pane can perform a successful
/// send followed by a failing one.
private final class SwitchablePlanner: NativeChatContextPlanning, @unchecked Sendable {
    private var error: NativeChatContextPlanningError?
    private let real = NativeChatContextPlanner()
    @MainActor func refuse(with error: NativeChatContextPlanningError) { self.error = error }
    func plan(
        thread: NativeChatThreadRecord,
        excludingPromptMessageID: UUID?,
        prompt: String,
        checkpoint: NativeChatContextCheckpoint?,
        retrievedContext: [NativeChatRetrievedContext],
        budget: NativeChatContextBudget
    ) throws -> NativeChatContextPlan {
        if let error { throw error }
        return try real.plan(thread: thread, excludingPromptMessageID: excludingPromptMessageID,
                             prompt: prompt, checkpoint: checkpoint,
                             retrievedContext: retrievedContext, budget: budget)
    }
}

/// Plans successfully with a distinctive synthetic leading message plus the real
/// projection, or refuses with one exact error. Source attribution remains a valid
/// partition so automatic coverage validation can distinguish the synthetic entry
/// without mistaking the fixture for uncovered durable history.
private struct SubstitutingPlanner: NativeChatContextPlanning {
    let content: String
    var refuseWith: NativeChatContextPlanningError?
    var reportedBudget: NativeChatContextBudget = .nativeDefault
    func plan(
        thread: NativeChatThreadRecord,
        excludingPromptMessageID: UUID?,
        prompt: String,
        checkpoint: NativeChatContextCheckpoint?,
        retrievedContext: [NativeChatRetrievedContext],
        budget: NativeChatContextBudget
    ) throws -> NativeChatContextPlan {
        if let refuseWith { throw refuseWith }
        let projected = try NativeChatRequestHistoryProjector.history(
            from: thread,
            excludingPromptMessageID: excludingPromptMessageID,
            prompt: prompt
        )
        let history = [NativeChatHistoryMessage(role: .user, content: content)] + projected
        let retainedSourceMessageIDs = thread.messages.compactMap {
            $0.id == excludingPromptMessageID ? nil : $0.id
        }
        return NativeChatContextPlan(
            checkpoint: nil,
            retrievedContext: [],
            history: history,
            retainedSourceMessageIDs: retainedSourceMessageIDs,
            omittedSourceMessageIDs: [],
            measurements: NativeChatContextMeasurements(contents: [prompt] + history.map(\.content)),
            budget: reportedBudget
        )
    }
}

private actor PlanningRuntime: NativeChatRuntime {
    private(set) var requests: [NativeRuntimeGenerateRequest] = []

    enum DispatchMode: Sendable {
        case immediate
        case holdUntilRelease(failure: Error?)
        /// Emit `.accepted` and one delta — so the run really does publish
        /// accounting and present partial output — then park or fail. This is how
        /// the cancel-after-partial-output and fail-after-first-event paths are
        /// reached without a sleep.
        case deltaThen(failure: Error?, holds: Bool)
        /// Emit `.accepted` and one delta, park, and then after release deliver a
        /// further delta and a completion. Unlike `deltaThen(holds: true)`, which
        /// only calls `finish()` on release, this attempts events AFTER the test
        /// has cancelled. The cancelled consumer may never receive those events.
        case deltaThenMoreAfterRelease
    }

    private var dispatchMode: DispatchMode = .immediate
    private var requestWaiters: [CheckedContinuation<NativeRuntimeGenerateRequest, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private var completionWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var completedRequests: Set<String> = []
    private var cancellationWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var cancelledRequests: Set<String> = []

    nonisolated func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool {
        request.contextPolicy != nil
    }

    nonisolated func prepareRun(
        for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?
    ) throws -> NativePreparedRuntimeRun {
        guard let policy = request.contextPolicy else { throw NativeRuntimeError.unsupportedContextPolicy }
        let ledger = NativeRuntimeContextAccounting(requestID: request.requestID, policy: policy)
        let receipt = try NativeRuntimeContextSettlement(charges: [], cleanupConfirmed: true)
        return NativePreparedRuntimeRun(
            requestID: request.requestID,
            start: { [self] in preparedEvents(for: request, ledger: ledger, receipt: receipt) },
            cancel: { [self] in
                ledger.freeze()
                Task { await cancel(requestID: request.requestID) }
            },
            cleanup: { _ in .settled },
            acknowledge: { true },
            contextAccounting: { ledger.snapshot }
        )
    }

    private nonisolated func preparedEvents(
        for request: NativeRuntimeGenerateRequest,
        ledger: NativeRuntimeContextAccounting,
        receipt: NativeRuntimeContextSettlement
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        let upstream = events(for: request)
        return AsyncThrowingStream { continuation in
            let forwarder = Task {
                defer { ledger.freeze() }
                do {
                    for try await event in upstream {
                        switch event {
                        case .completed, .fileProposal:
                            try ledger.record(settlement: receipt)
                            continuation.yield(.contextSettled(receipt))
                        default:
                            break
                        }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                ledger.freeze()
                forwarder.cancel()
            }
        }
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                // Recording and reading the mode happen in ONE actor turn. Split
                // across two hops, the test's `releaseHeldEvents` — which the
                // record itself unblocks — races this read, and on the losing
                // interleaving the injected failure is already gone and the
                // stream completes successfully instead. That is exactly the
                // defect this fixture had; two hops would restore it as a flake.
                let mode = await recordCapturingMode(request)
                if case .deltaThenMoreAfterRelease = mode {
                    continuation.yield(.accepted)
                    continuation.yield(.delta("partial answer"))
                    await waitForRelease()
                    // Post-cancellation traffic, deliberately.
                    continuation.yield(.delta(" continued after cancellation"))
                    continuation.yield(.completed(text: "partial answer continued after cancellation",
                                                 finishReason: "stop", usage: nil))
                    continuation.finish()
                    await markCompleted(request.requestID)
                    return
                }
                if case .deltaThen(let failure, let holds) = mode {
                    continuation.yield(.accepted)
                    continuation.yield(.delta("partial answer"))
                    if holds { await waitForRelease() }
                    if let failure {
                        continuation.finish(throwing: failure)
                    } else {
                        continuation.finish()
                    }
                    await markCompleted(request.requestID)
                    return
                }
                if case .holdUntilRelease = mode {
                    await waitForRelease()
                }
                if case .holdUntilRelease(let failure) = mode, let requestError = failure {
                    continuation.finish(throwing: requestError)
                    await markCompleted(request.requestID)
                    return
                }
                continuation.yield(.accepted)
                continuation.yield(.completed(text: "New answer", finishReason: "stop", usage: nil))
                continuation.finish()
                await markCompleted(request.requestID)
            }
        }
    }

    func waitForFirstRequest() async -> NativeRuntimeGenerateRequest {
        if let first = requests.first { return first }
        return await withCheckedContinuation { continuation in
            requestWaiters.append(continuation)
        }
    }

    func holdEventsUntilReleased() async {
        released = false
        dispatchMode = .holdUntilRelease(failure: nil)
    }

    func holdEventsUntilReleased(throwing error: Error) async {
        released = false
        dispatchMode = .holdUntilRelease(failure: error)
    }

    /// Deliver `.accepted` plus one delta, then park. The run has genuinely
    /// dispatched and published by the time the test acts.
    func holdAfterFirstDelta(endingWith error: Error? = nil) async {
        released = false
        dispatchMode = .deltaThen(failure: error, holds: true)
    }

    /// Deliver `.accepted` plus one delta, park, then deliver more events after
    /// the release so the producer attempts post-cancellation events.
    func holdThenDeliverMoreAfterRelease() async {
        released = false
        dispatchMode = .deltaThenMoreAfterRelease
    }

    /// Deliver `.accepted` plus one delta, then fail without holding.
    func failAfterFirstDelta(_ error: Error) async {
        released = true
        dispatchMode = .deltaThen(failure: error, holds: false)
    }

    /// Deliberately does NOT reset `dispatchMode`: a stream already samples the
    /// mode atomically with recording, and resetting it here is what destroyed
    /// the injected failure before it could be delivered.
    func releaseHeldEvents() async {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitForCompletion(of requestID: String) async {
        if completedRequests.contains(requestID) { return }
        await withCheckedContinuation { continuation in
            completionWaiters[requestID, default: []].append(continuation)
        }
    }

    func waitForCancellation(of requestID: String) async {
        if cancelledRequests.contains(requestID) { return }
        await withCheckedContinuation { continuation in
            cancellationWaiters[requestID, default: []].append(continuation)
        }
    }

    func cancel(requestID: String) async {
        cancelledRequests.insert(requestID)
        if let waiters = cancellationWaiters[requestID] {
            cancellationWaiters[requestID] = nil
            for waiter in waiters { waiter.resume() }
        }
    }

    private func record(_ request: NativeRuntimeGenerateRequest) {
        requests.append(request)
        let waiters = requestWaiters
        requestWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: request) }
    }

    /// Records the request and samples the dispatch mode without an intervening
    /// suspension, so the mode a stream acts on is the one in force when the
    /// request arrived.
    private func recordCapturingMode(_ request: NativeRuntimeGenerateRequest) -> DispatchMode {
        record(request)
        return dispatchMode
    }



    /// A latch, not a single slot. The previous version returned immediately for
    /// any second waiter (inverted guard) and dropped a release that arrived
    /// before anyone waited (lost wakeup).
    private func waitForRelease() async {
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    /// Resumes anything still parked, so a test that never releases does not
    /// leave a checked continuation suspended for the life of the process.
    func drainForTeardown() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func markCompleted(_ requestID: String) {
        completedRequests.insert(requestID)
        guard let waiters = completionWaiters.removeValue(forKey: requestID) else { return }
        for waiter in waiters { waiter.resume() }
    }
}
