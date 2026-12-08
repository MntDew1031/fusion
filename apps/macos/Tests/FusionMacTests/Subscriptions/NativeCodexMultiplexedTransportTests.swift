import Foundation
import XCTest
@testable import FusionMac

/// Focused cases for the shared frame pump. These exercise ordering, bounded
/// early-event replay, attribution and receipt access control against fixtures.
/// They prove no physical process, native cleanup or concurrent production chat.
final class NativeCodexMultiplexedTransportTests: XCTestCase {
    typealias Run = NativeCodexMultiplexedRPCBudget.Run

    func testUnknownNotificationsNeverAllocateIdentityOrBlockAnOwnedTurn() async throws {
        let h = TransportHarness()
        let global = try NativeCodexProtocol.encode(["method": "future/global", "extra": true])
        let accepted = await h.transport.consume(global); XCTAssertTrue(accepted)
        let run = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(run, thread: "T-A", before: [try NativeCodexProtocol.encode(["method": "future/unassociated", "params": ["threadId": "not-yet-owned", "turnId": "not-yet-owned", "thread": ["id": "metadata"]]]), Wire.threadStarted("T-A"),
            NativeCodexProtocol.encode(["method": "future/early", "params": ["threadId": "T-A", "turnId": "not-confirmed"]]),
            NativeCodexProtocol.encode(["method": "future/shape", "params": ["opaque", "array"]])])
        try await h.bindTurn(run, thread: "T-A", turn: "U-A")
        let scoped = try NativeCodexProtocol.encode(["method": "future/scoped", "params": ["threadId": "T-A", "turnId": "U-A"]])
        let scopedAccepted = await h.transport.consume(scoped); XCTAssertTrue(scopedAccepted)
        try await h.completeTurn(run, thread: "T-A", turn: "U-A", item: "I-A", text: "answer")
        XCTAssertEqual(h.events.events("A"), [.accepted, .delta("answer"), .completed("answer")])
        let afterTerminal = await h.transport.consume(scoped); XCTAssertTrue(afterTerminal)
        let foreign = try NativeCodexProtocol.encode(["method": "future/scoped", "params": ["threadId": "T-A", "turnId": "foreign"]])
        let ignored = await h.transport.consume(foreign); XCTAssertTrue(ignored)
        let actionable = try NativeCodexProtocol.encode(["method": "turn/completed", "params": ["threadId": "T-A", "turn": ["id": "foreign", "status": "completed"]]])
        let rejected = await h.transport.consume(actionable); XCTAssertFalse(rejected)
    }

    func testModerationMetadataStaysWithItsActiveOwnerWithoutProgressOrRevivingASeal() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A"); try await h.bindTurn(a, thread: "T-A", turn: "U-A")
        let b = try await h.transport.admit(model: "m", deliver: h.events.sink("B"))
        try await h.bindThread(b, thread: "T-B"); try await h.bindTurn(b, thread: "T-B", turn: "U-B")
        let metadata = try NativeCodexProtocol.encode(["method": "turn/moderationMetadata", "params": ["threadId": "T-A", "turnId": "U-A", "metadata": ["approved": true]]])
        await h.transport.consume(metadata)
        await h.transport.consume(try Wire.itemStarted(thread: "T-B", turn: "U-B", item: "I-B") + Wire.delta(thread: "T-B", turn: "U-B", item: "I-B", text: "beta"))
        XCTAssertEqual(h.events.events("A"), [.accepted])
        XCTAssertEqual(h.events.events("B"), [.accepted, .delta("beta")])
        await h.transport.sealRun(a)
        let sealedEvents = h.events.events("A")
        await h.transport.consume(metadata)
        XCTAssertEqual(h.events.events("A"), sealedEvents)
        XCTAssertFalse(h.budget.isRunOpen(a)); XCTAssertTrue(h.budget.isRunOpen(b))
        let failure = await h.transport.failure; XCTAssertNil(failure)
    }

    func testModerationMetadataDoesNotWidenEarlyTextAdmission() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A")
        await h.transport.consume(try NativeCodexProtocol.encode(["method": "turn/moderationMetadata", "params": ["threadId": "T-A", "turnId": "U-A", "metadata": NSNull()]]))
        let failure = await h.transport.failure; XCTAssertNotNil(failure)
        XCTAssertFalse(h.budget.isRunOpen(a)); XCTAssertEqual(h.events.events("A"), [])
    }

    func testCapturedReasoningEffortBelongsToEachMultiplexedRun() async throws {
        let h = TransportHarness()
        for (index, effort) in (["vendor-custom", nil] as [String?]).enumerated() {
            let run = try await h.transport.admit(model: "m", reasoningEffort: effort, deliver: h.events.sink("R\(index)"))
            try await h.bindThread(run, thread: "T-\(index)")
            let baseline = h.wire.all.count
            try await h.bindTurn(run, thread: "T-\(index)", turn: "U-\(index)")
            let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: h.wire.all[baseline]) as? [String: Any])
            let params = try XCTUnwrap(frame["params"] as? [String: Any])
            XCTAssertEqual(params["effort"] as? String, effort)
        }
    }

    // MARK: - 1. Startup ordering in both directions and in one chunk

    func testThreadResponseBeforeItsStartedNotificationBindsTheExactOwner() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A")
        await h.transport.consume(try Wire.threadStarted("T-A"))

        let bound = await h.transport.binding(for: a)
        let binding = try XCTUnwrap(bound)
        let failure = await h.transport.failure
        XCTAssertEqual(binding.threadID, "T-A")
        XCTAssertTrue(binding.early.isEmpty)
        XCTAssertNil(failure)
    }

    func testStartedNotificationBeforeTheResponseIsBufferedThenReplayed() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A", before: [try Wire.threadStarted("T-A")])

        let bound = await h.transport.binding(for: a)
        let binding = try XCTUnwrap(bound)
        let failure = await h.transport.failure
        XCTAssertEqual(binding.threadID, "T-A")
        XCTAssertTrue(binding.early.isEmpty, "the buffered event must be replayed and released")
        XCTAssertNil(failure)
    }

    func testResponseAndNotificationInOneReaderChunkApplyInWireOrder() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let baseline = h.wire.all.count
        let task = Task { try await h.transport.startThread(a) }
        let id = try await h.writtenID(after: baseline)
        // One chunk: the binding effect of the first line must be visible to the
        // second line without any intervening suspension.
        await h.transport.consume(try Wire.threadResult(id: id, thread: "T-A")
            + Wire.threadStarted("T-A"))
        try await task.value

        let bound = await h.transport.binding(for: a)
        let binding = try XCTUnwrap(bound)
        let failure = await h.transport.failure
        XCTAssertEqual(binding.threadID, "T-A")
        XCTAssertNil(failure)
    }

    // MARK: - 2. A later frame never lands on an unbound or different owner

    func testALaterFrameInTheSameChunkReachesOnlyItsOwnOwner() async throws {
        let h = TransportHarness()
        let b = try await h.transport.admit(model: "m", deliver: h.events.sink("B"))
        try await h.bindThread(b, thread: "T-B")
        try await h.bindTurn(b, thread: "T-B", turn: "U-B")
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let baseline = h.wire.all.count
        let task = Task { try await h.transport.startThread(a) }
        let id = try await h.writtenID(after: baseline)

        await h.transport.consume(try Wire.threadResult(id: id, thread: "T-A")
            + Wire.itemStarted(thread: "T-B", turn: "U-B", item: "I-B")
            + Wire.delta(thread: "T-B", turn: "U-B", item: "I-B", text: "beta"))
        try await task.value

        let bound = await h.transport.binding(for: a)
        let binding = try XCTUnwrap(bound)
        XCTAssertEqual(h.events.events("B"), [.accepted, .delta("beta")])
        XCTAssertEqual(h.events.events("A"), [])
        XCTAssertEqual(binding.threadID, "T-A")
    }

    // MARK: - 3. Only the allocation handshake waits

    func testSiblingGenerationAndAccountRPCsProgressWhileAHandshakeIsPending() async throws {
        let h = TransportHarness()
        let b = try await h.transport.admit(model: "m", deliver: h.events.sink("B"))
        try await h.bindThread(b, thread: "T-B")
        try await h.bindTurn(b, thread: "T-B", turn: "U-B")
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let baseline = h.wire.all.count
        let pending = Task { try await h.transport.startThread(a) }
        let threadID = try await h.writtenID(after: baseline)

        // B streams while A's thread/start has no reply at all.
        await h.transport.consume(try Wire.itemStarted(thread: "T-B", turn: "U-B", item: "I-B"))
        await h.transport.consume(try Wire.delta(thread: "T-B", turn: "U-B", item: "I-B", text: "beta"))
        // An unrelated account request also resolves.
        let catalogueBaseline = h.wire.all.count
        let catalogue = Task { try await h.transport.accountRequest(.models()) }
        let catalogueID = try await h.writtenID(after: catalogueBaseline)
        await h.transport.consume(try NativeCodexProtocol.encode(["id": catalogueID, "result": ["models": []]]))
        _ = try await catalogue.value

        let unbound = await h.transport.binding(for: a)?.threadID
        XCTAssertEqual(h.events.events("B"), [.accepted, .delta("beta")])
        XCTAssertNil(unbound)
        await h.transport.consume(try Wire.threadResult(id: threadID, thread: "T-A"))
        try await pending.value
        let bound = await h.transport.binding(for: a)
        let binding = try XCTUnwrap(bound)
        XCTAssertEqual(binding.threadID, "T-A")
    }

    // MARK: - 4. Rejected candidates and exhausted buffering never publish

    func testAnEarlyCandidateThatDiffersFromTheResponseSealsWithoutPublishing() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let baseline = h.wire.all.count
        let task = Task { try await h.transport.startThread(a) }
        let id = try await h.writtenID(after: baseline)
        await h.transport.consume(try Wire.threadStarted("T-early"))
        await h.transport.consume(try Wire.threadResult(id: id, thread: "T-other"))

        await XCTAssertThrowsErrorAsync(try await task.value)
        let failure = await h.transport.failure
        XCTAssertNotNil(failure)
        XCTAssertEqual(h.events.events("A"), [])
        XCTAssertFalse(h.budget.isRunOpen(a))
    }

    func testExhaustedEarlyBufferingSealsOnlyThatRun() async throws {
        let h = TransportHarness()
        let b = try await h.transport.admit(model: "m", deliver: h.events.sink("B"))
        try await h.bindThread(b, thread: "T-B")
        try await h.bindTurn(b, thread: "T-B", turn: "U-B")
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let baseline = h.wire.all.count
        let task = Task { try await h.transport.startThread(a) }
        _ = try await h.writtenID(after: baseline)

        for _ in 0...NativeCodexMultiplexedRunBinding.maximumEarlyEvents {
            await h.transport.consume(try Wire.warning(thread: "T-early"))
        }

        let failure = await h.transport.failure
        XCTAssertNil(failure, "attributed excess must not seal the connection")
        XCTAssertFalse(h.budget.isRunOpen(a))
        XCTAssertTrue(h.budget.isRunOpen(b))
        await h.transport.sealAccount()
        _ = try? await task.value
    }

    func testAnEventForAnUnknownThreadWithNoHandshakeSealsTheConnection() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A")

        await h.transport.consume(try Wire.threadStarted("T-foreign"))

        let failure = await h.transport.failure
        XCTAssertNotNil(failure)
        XCTAssertEqual(h.events.events("A"), [])
    }

    // MARK: - 57B3: error notifications on the shared connection

    /// The shared connection reads only the closed codexErrorInfo label. Each
    /// label, and an unknown one, gives its fixed failure; vendor text never
    /// reaches a run, and a retrying notice changes nothing.
    func testErrorNotificationOnTheSharedConnectionUsesOnlyTheClosedLabel() async throws {
        let secret = "SYNTHETIC_SECRET token=fake-token Cookie: fake-cookie Authorization: Bearer fake account@example.invalid"
        let cases: [(Any, NativeCodexTransportError, String)] = [
            ("unauthorized", .signedOut, "codex-text-signed-out"),
            ("usageLimitExceeded", .usageLimit, "codex-text-usage-limit"),
            (["responseStreamDisconnected": ["httpStatusCode": NSNull()]], .connectionDropped, "codex-text-connection-dropped"),
            (["responseStreamConnectionFailed": ["httpStatusCode": 502]], .connectionDropped, "codex-text-connection-dropped"),
            (["httpConnectionFailed": ["httpStatusCode": NSNull()]], .connectionDropped, "codex-text-connection-dropped"),
            ("contextWindowExceeded", .remoteFailure, "codex-text-reply-failed"),
            ("sessionBudgetExceeded", .remoteFailure, "codex-text-reply-failed"),
            ("serverOverloaded", .remoteFailure, "codex-text-reply-failed"),
            ("cyberPolicy", .remoteFailure, "codex-text-reply-failed"),
            ("misalignmentPolicyViolation", .remoteFailure, "codex-text-reply-failed"),
            ("internalServerError", .remoteFailure, "codex-text-reply-failed"),
            ("badRequest", .remoteFailure, "codex-text-reply-failed"),
            ("threadRollbackFailed", .remoteFailure, "codex-text-reply-failed"),
            ("sandboxError", .remoteFailure, "codex-text-reply-failed"),
            ("other", .remoteFailure, "codex-text-reply-failed"),
            (["responseTooManyFailedAttempts": ["httpStatusCode": NSNull()]], .remoteFailure, "codex-text-reply-failed"),
            (["activeTurnNotSteerable": ["turnKind": "review"]], .remoteFailure, "codex-text-reply-failed"),
            (["activeTurnNotSteerable": ["turnKind": "compact"]], .remoteFailure, "codex-text-reply-failed"),
            (["aFutureObjectLabel": ["httpStatusCode": 401]], .remoteFailure, "codex-text-reply-failed"),
            ("a-future-label", .remoteFailure, "codex-text-reply-failed"),
            (NSNull(), .remoteFailure, "codex-text-reply-failed"),
        ]
        for (info, expected, code) in cases {
            let h = TransportHarness()
            let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
            try await h.bindThread(a, thread: "T-A"); try await h.bindTurn(a, thread: "T-A", turn: "U-A")
            await h.transport.consume(try Wire.itemStarted(thread: "T-A", turn: "U-A", item: "I-A")
                + Wire.delta(thread: "T-A", turn: "U-A", item: "I-A", text: "partial"))
            // A retrying notice is not terminal: the run keeps streaming.
            await h.transport.consume(try Wire.error(thread: "T-A", turn: "U-A", info: info, message: secret, willRetry: true))
            let retrying = await h.transport.failure
            XCTAssertNil(retrying, "\(info)")
            await h.transport.consume(try Wire.delta(thread: "T-A", turn: "U-A", item: "I-A", text: " more"))
            XCTAssertEqual(h.events.events("A"), [.accepted, .delta("partial"), .delta(" more")], "\(info)")
            // The final notice gives the closed failure and nothing more is published.
            await h.transport.consume(try Wire.error(thread: "T-A", turn: "U-A", info: info, message: secret, willRetry: false))
            let failure = await h.transport.failure
            XCTAssertEqual(failure, expected, "\(info)")
            let mapped = NativeCodexChatRuntime.failure(try XCTUnwrap(failure))
            XCTAssertEqual(mapped as? NativeRuntimeError, .runtimeFailure(code: code, message: ""), "\(info)")
            await h.transport.consume(try Wire.delta(thread: "T-A", turn: "U-A", item: "I-A", text: " late"))
            XCTAssertEqual(h.events.events("A"), [.accepted, .delta("partial"), .delta(" more")], "\(info)")
            let decoded = String(describing: failure) + String(reflecting: mapped) + mapped.localizedDescription
            for marker in ["SYNTHETIC_SECRET", "fake-token", "fake-cookie", "Bearer fake", "account@example.invalid"] {
                XCTAssertFalse(decoded.contains(marker), "\(info): \(marker)")
            }
        }
        // A failed turn carries the same closed label on the shared connection.
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A"); try await h.bindTurn(a, thread: "T-A", turn: "U-A")
        await h.transport.consume(try NativeCodexProtocol.encode(["method": "turn/completed", "params": ["threadId": "T-A",
            "turn": ["id": "U-A", "status": "failed", "items": [], "error": ["message": secret, "codexErrorInfo": "unauthorized"]]]]))
        let failed = await h.transport.failure
        XCTAssertEqual(failed, .signedOut)
    }

    /// Recorded behaviour, unchanged by 57B2: a run's terminal failure is not attributed
    /// to that run alone, so it seals the whole shared connection, siblings included.
    func testARunsTerminalFailureSealsTheSharedConnectionAndItsSibling() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let b = try await h.transport.admit(model: "m", deliver: h.events.sink("B"))
        try await h.bindThread(a, thread: "T-A"); try await h.bindTurn(a, thread: "T-A", turn: "U-A")
        try await h.bindThread(b, thread: "T-B"); try await h.bindTurn(b, thread: "T-B", turn: "U-B")
        await h.transport.consume(try Wire.error(thread: "T-A", turn: "U-A", info: "usageLimitExceeded", message: "m", willRetry: false))
        let failure = await h.transport.failure
        XCTAssertEqual(failure, .usageLimit)
        await h.transport.consume(try Wire.itemStarted(thread: "T-B", turn: "U-B", item: "I-B"))
        XCTAssertEqual(h.events.events("B"), [.accepted], "The sibling publishes nothing after the shared connection is sealed")
    }

    // MARK: - 5. Stop keeps ownership and never republishes

    func testStopBeforeAcknowledgementPublishesNothingAndLeavesTheSiblingAlone() async throws {
        let h = TransportHarness()
        let b = try await h.transport.admit(model: "m", deliver: h.events.sink("B"))
        try await h.bindThread(b, thread: "T-B")
        try await h.bindTurn(b, thread: "T-B", turn: "U-B")
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let baseline = h.wire.all.count
        let task = Task { try await h.transport.startThread(a) }
        let id = try await h.writtenID(after: baseline)

        await h.transport.sealRun(a)
        await h.transport.consume(try Wire.threadResult(id: id, thread: "T-A"))
        try await task.value
        // The late acknowledgement fills identity for cleanup only.
        await h.transport.consume(try Wire.threadStarted("T-A"))

        XCTAssertEqual(h.events.events("A"), [])
        XCTAssertFalse(h.budget.isRunOpen(a))
        await h.transport.consume(try Wire.delta(thread: "T-B", turn: "U-B", item: "I-B", text: "beta"))
        XCTAssertEqual(h.events.events("B"), [.accepted])
    }

    func testNeverStartedProofRequiresAnUnclaimedThreadStartWrite() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        await h.transport.sealRun(a)

        let receipt = try await h.transport.retire(a)
        let connection = await h.transport.connectionID
        XCTAssertEqual(receipt.proof, .neverStarted)
        XCTAssertTrue(receipt.identifies(a, connection: connection))
        XCTAssertFalse(receipt.encounteredWriteFailure)
    }

    // MARK: - 6. Server requests route by exact owner

    func testIdenticalServerCallIDsRouteToTheirExactOwners() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let b = try await h.transport.admit(model: "m", deliver: h.events.sink("B"))
        try await h.bindThread(a, thread: "T-A")
        try await h.bindThread(b, thread: "T-B")
        let before = h.wire.all.count

        await h.transport.consume(try Wire.serverRequest(id: "s1", thread: "T-A", call: "same-call")
            + Wire.serverRequest(id: "s2", thread: "T-B", call: "same-call"))
        try await h.wire.waitForCount(before + 2)

        let countA = await h.transport.binding(for: a)?.serverRequestCount
        let countB = await h.transport.binding(for: b)?.serverRequestCount
        let failure = await h.transport.failure
        XCTAssertEqual(countA, 1)
        XCTAssertEqual(countB, 1)
        XCTAssertNil(failure)
        // Generation is not admitted, so each owner's reply is a denial.
        for frame in h.wire.all.suffix(2) {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any])
            XCTAssertNotNil(object["error"])
        }
    }

    func testADuplicateServerRequestIDSealsTheConnection() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A")

        await h.transport.consume(try Wire.serverRequest(id: "s1", thread: "T-A", call: "c"))
        await h.transport.consume(try Wire.serverRequest(id: "s1", thread: "T-A", call: "c"))

        let failure = await h.transport.failure
        XCTAssertNotNil(failure)
    }

    // MARK: - 7. Shared failure seals every run honestly

    func testAMalformedSharedFrameSealsEveryRunWithoutResubmission() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let b = try await h.transport.admit(model: "m", deliver: h.events.sink("B"))
        try await h.bindThread(a, thread: "T-A")
        try await h.bindThread(b, thread: "T-B")

        await h.transport.consume(Data("{not json}\n".utf8))

        let failure = await h.transport.failure
        XCTAssertNotNil(failure)
        XCTAssertFalse(h.budget.isRunOpen(a))
        XCTAssertFalse(h.budget.isRunOpen(b))
        XCTAssertNotNil(h.router.terminalError)
        await XCTAssertThrowsErrorAsync(try await h.transport.startTurn(b, prompt: "again"))
    }

    // MARK: - 8. Receipts require bound, single-use native settlement

    func testARetiredThreadCannotRegainAnExecutableBinding() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A")
        try await h.bindTurn(a, thread: "T-A", turn: "U-A")
        try await h.completeTurn(a, thread: "T-A", turn: "U-A", item: "I-A", text: "done")

        let receipt = try await h.transport.retire(a)
        XCTAssertEqual(receipt.proof, .vendorTerminal)

        let ignoredBefore = await h.transport.ignoredFrameCount
        await h.transport.consume(try Wire.threadStarted("T-A"))
        let failure = await h.transport.failure
        let ignoredAfter = await h.transport.ignoredFrameCount
        XCTAssertNil(failure)
        XCTAssertEqual(ignoredAfter, ignoredBefore + 1)
        XCTAssertEqual(h.events.events("A"), [.accepted, .delta("done"), .completed("done")])
    }

    func testNativeAdmissionIsMintedPerRunAndRetiredWithIt() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let b = try await h.transport.admit(model: "m", deliver: h.events.sink("B"))

        let admissionA = try await h.transport.nativeAdmission(for: a)
        let admissionB = try await h.transport.nativeAdmission(for: b)
        let repeated = try await h.transport.nativeAdmission(for: a)
        XCTAssertFalse(admissionA === admissionB, "a native session must bind one run only")
        XCTAssertTrue(repeated === admissionA,
                      "the token is minted once at admission, not per request")

        await h.transport.sealRun(a)
        _ = try await h.transport.retire(a)
        await XCTAssertThrowsErrorAsync(try await h.transport.nativeAdmission(for: a))
    }

    func testRetirementIsIdempotentAndScopedToItsOwnRun() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let b = try await h.transport.admit(model: "m", deliver: h.events.sink("B"))
        await h.transport.sealRun(a)
        await h.transport.sealRun(b)

        let first = try await h.transport.retire(a)
        let repeated = try await h.transport.retire(a)
        let connection = await h.transport.connectionID
        XCTAssertEqual(first.proof, repeated.proof)
        XCTAssertTrue(repeated.identifies(a, connection: connection),
                      "a repeated retirement returns the original receipt, never a second pass")
        // Retiring one run leaves its sibling independently retirable.
        let sibling = try await h.transport.retire(b)
        XCTAssertEqual(sibling.proof, .neverStarted)
    }

    func testACreatedThreadMustBeResolvedBeforeTheNoStartProof() async throws {
        // Every server request in this component is denied and never dispatched,
        // so the text-only proof applies. But this run really created a vendor
        // thread, so it cannot claim "never started" until that thread is
        // unsubscribed: the native witness for the other overload has no
        // producer yet, and step C owns it.
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A")
        await h.transport.consume(try Wire.serverRequest(id: "s1", thread: "T-A", call: "c"))
        await h.transport.sealRun(a)

        // A created but unresolved thread must never be abandoned on the account.
        await XCTAssertThrowsErrorAsync(try await h.transport.retire(a))

        let baseline = h.wire.all.count
        let task = Task { try await h.transport.unsubscribe(a) }
        let id = try await h.writtenID(after: baseline)
        await h.transport.consume(try Wire.unsubscribed(id: id))
        try await task.value

        let receipt = try await h.transport.retire(a)
        let binding = await h.transport.binding(for: a)
        XCTAssertEqual(receipt.proof, .neverStarted)
        XCTAssertNil(binding)
    }

    /// (2) Only the exact acknowledgement resolves a created thread; an empty or
    /// wrong-status success must never become a no-start proof.
    func testMalformedUnsubscribeAcknowledgementsResolveNothing() async throws {
        for result in [["status": "closed"], [:]] {
            let h = TransportHarness()
            let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
            try await h.bindThread(a, thread: "T-A")
            await h.transport.sealRun(a)

            let baseline = h.wire.all.count
            let task = Task { try await h.transport.unsubscribe(a) }
            let id = try await h.writtenID(after: baseline)
            await h.transport.consume(try NativeCodexProtocol.encode(["id": id, "result": result]))
            await XCTAssertThrowsErrorAsync(try await task.value)

            let failure = await h.transport.failure
            XCTAssertNotNil(failure, "a malformed acknowledgement is shared protocol damage")
            await XCTAssertThrowsErrorAsync(try await h.transport.retire(a))
        }
    }

    /// Sealing must not discharge cleanup RPCs: Stop needs its interrupt, and a
    /// created thread needs its unsubscribe, after the run is already sealed.
    func testSealingPreservesTheCleanupRPCsAStoppedRunStillNeeds() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A")
        try await h.bindTurn(a, thread: "T-A", turn: "U-A")

        await h.transport.sealRun(a)
        let baseline = h.wire.all.count
        let task = Task { try await h.transport.interrupt(a) }
        let id = try await h.writtenID(after: baseline)
        // Sealing again must not cancel the in-flight cleanup route.
        await h.transport.sealRun(a)
        await h.transport.consume(try NativeCodexProtocol.encode(["id": id, "result": [:]]))
        try await task.value

        let failure = await h.transport.failure
        XCTAssertNil(failure)
        XCTAssertEqual(h.wire.all.count, baseline + 1, "the interrupt must reach the wire")
    }

    /// A cancelled start must close its own admission, so the job still queued
    /// behind a held predecessor can never write afterwards.
    func testCancellingAQueuedUnclaimedStartNeverWrites() async throws {
        let h = TransportHarness(holdReturnAfter: 0)
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        // The leader occupies the queue and is held inside its own return hook.
        let leading = Task { try await h.transport.accountRequest(.models()) }
        try await h.wire.waitForCount(1)
        await h.gate.waitUntilHeld()

        // The start is accepted behind it, so its root has not reached admission.
        let blocked = Task { try await h.transport.startThread(a) }
        await h.settleQueue()
        XCTAssertEqual(h.wire.all.count, 1, "the start must still be queued behind the leader")

        blocked.cancel()
        await h.settleQueue()
        // Admission closed synchronously on cancellation, so releasing the queue
        // now lets the root run and refuse itself rather than write.
        h.gate.release()
        await XCTAssertThrowsErrorAsync(try await blocked.value)
        await h.settleQueue()

        XCTAssertEqual(h.wire.all.count, 1, "a cancelled queued start must never write")
        XCTAssertFalse(h.budget.isRunOpen(a))

        // Nothing was ever written for this run, so it retires on the
        // authoritative no-start path, and a repeat returns the same receipt.
        let receipt = try await h.transport.retire(a)
        let repeated = try await h.transport.retire(a)
        XCTAssertEqual(receipt.proof, .neverStarted)
        XCTAssertEqual(repeated.proof, .neverStarted)

        await h.transport.sealAccount()
        await XCTAssertThrowsErrorAsync(try await leading.value)
        await h.transport.joinAccountWork()
    }
    // MARK: - Regressions for the reviewed v1 findings

    /// (1) A sealed connection is not physical drain evidence, so no receipt may
    /// be minted from it while a claimed startup is still ambiguous.
    func testASealedConnectionAloneCannotRetireAnAmbiguousRun() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let baseline = h.wire.all.count
        let task = Task { try await h.transport.startThread(a) }
        _ = try await h.writtenID(after: baseline)

        await h.transport.sealAccount(.childExited)
        _ = try? await task.value
        await XCTAssertThrowsErrorAsync(try await h.transport.retire(a))
    }

    /// (2) A startup whose write was claimed keeps its route when sealed: bytes
    /// may already have escaped, so its identity stays owned for a late
    /// acknowledgement instead of being discharged.
    func testSealingAClaimedStartupRetainsItsRouteForCleanup() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let baseline = h.wire.all.count
        let task = Task { try await h.transport.startThread(a) }
        let id = try await h.writtenID(after: baseline)
        await h.settleQueue()

        await h.transport.sealRun(a)
        // The route survives the seal, so retirement must refuse while ambiguous.
        await XCTAssertThrowsErrorAsync(try await h.transport.retire(a))
        // The late acknowledgement still resolves it for cleanup.
        await h.transport.consume(try Wire.threadResult(id: id, thread: "T-A"))
        try await task.value
        let bound = await h.transport.binding(for: a)
        XCTAssertEqual(bound?.threadID, "T-A")
        XCTAssertEqual(h.events.events("A"), [], "a sealed run publishes nothing")
    }

    /// (2) Cancelling the awaiting task must also resume it, while the claimed
    /// route stays live so a late acknowledgement can still serve cleanup.
    func testCancellingAnAwaitingStartupResumesWithoutLosingTheRoute() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let baseline = h.wire.all.count
        let task = Task { try await h.transport.startThread(a) }
        let id = try await h.writtenID(after: baseline)

        task.cancel()
        await XCTAssertThrowsErrorAsync(try await task.value)
        // The late acknowledgement is still accepted and still binds identity.
        await h.transport.consume(try Wire.threadResult(id: id, thread: "T-A"))
        let bound = await h.transport.binding(for: a)
        let failure = await h.transport.failure
        XCTAssertEqual(bound?.threadID, "T-A")
        XCTAssertNil(failure)
    }

    /// (3) Stop must not make a run deaf: its exact terminal still has to arrive
    /// so it can retire, while publication stays closed and the sibling lives.
    func testASealedRunStillObservesItsTerminalWithoutPublishing() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        let b = try await h.transport.admit(model: "m", deliver: h.events.sink("B"))
        try await h.bindThread(a, thread: "T-A")
        try await h.bindTurn(a, thread: "T-A", turn: "U-A")
        try await h.bindThread(b, thread: "T-B")

        await h.transport.sealRun(a)
        try await h.completeTurn(a, thread: "T-A", turn: "U-A", item: "I-A", text: "done")

        XCTAssertEqual(h.events.events("A"), [.accepted], "no output after Stop")
        let receipt = try await h.transport.retire(a)
        XCTAssertEqual(receipt.proof, .vendorTerminal)
        XCTAssertTrue(h.budget.isRunOpen(b), "retiring A must not disturb B")
    }

    /// (4) Retirement has one owner: a reentrant call joins the original pass.
    func testConcurrentRetirementSharesOneOwner() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        await h.transport.sealRun(a)

        async let first = h.transport.retire(a)
        async let second = h.transport.retire(a)
        let receipts = try await [first, second]
        let connection = await h.transport.connectionID
        XCTAssertEqual(receipts.count, 2)
        XCTAssertTrue(receipts.allSatisfy { $0.identifies(a, connection: connection) })
        XCTAssertTrue(receipts.allSatisfy { $0.proof == .neverStarted })
    }

    /// (5) A completed reply must release its lane, so a second server request
    /// for the same owner is still answered.
    func testConsecutiveServerRepliesEachGetTheirOwnJoinedJob() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A")
        let baseline = h.wire.all.count

        await h.transport.consume(try Wire.serverRequest(id: "s1", thread: "T-A", call: "c1"))
        try await h.wire.waitForCount(baseline + 1)
        await h.settleQueue()
        await h.transport.consume(try Wire.serverRequest(id: "s2", thread: "T-A", call: "c2"))
        try await h.wire.waitForCount(baseline + 2)

        let failure = await h.transport.failure
        let count = await h.transport.binding(for: a)?.serverRequestCount
        XCTAssertNil(failure, "a finished reply must not keep occupying its lane")
        XCTAssertEqual(count, 2)
    }

    /// (6) A consumer that can accept no more output is that run's excess alone.
    func testARefusingConsumerSealsOnlyItsOwnRun() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.refusing("A"))
        let b = try await h.transport.admit(model: "m", deliver: h.events.sink("B"))
        try await h.bindThread(a, thread: "T-A")
        try await h.bindTurn(a, thread: "T-A", turn: "U-A")
        try await h.bindThread(b, thread: "T-B")
        try await h.bindTurn(b, thread: "T-B", turn: "U-B")

        let failure = await h.transport.failure
        XCTAssertNil(failure, "A's refusal must not seal the connection")
        XCTAssertFalse(h.budget.isRunOpen(a))
        XCTAssertTrue(h.budget.isRunOpen(b))
        await h.transport.consume(try Wire.itemStarted(thread: "T-B", turn: "U-B", item: "I-B"))
        await h.transport.consume(try Wire.delta(thread: "T-B", turn: "U-B", item: "I-B", text: "beta"))
        XCTAssertEqual(h.events.events("B"), [.accepted, .delta("beta")])
    }

    /// (7) A refused registration returns the reservation it never used, so the
    /// lifetime ceiling does not strand accounting and block rotation.
    func testAFailedRegistrationLeavesAccountingIdle() async throws {
        let h = TransportHarness()
        for _ in 0..<NativeCodexMultiplexedBindings.maximumLifetimeRuns {
            let run = try await h.transport.admit(model: "m", deliver: h.events.sink("x"))
            await h.transport.sealRun(run)
            _ = try await h.transport.retire(run)
        }
        // The next registration exceeds the lifetime ceiling while the budget
        // still has a free live slot, so reserveRun succeeds and register fails.
        await XCTAssertThrowsErrorAsync(
            try await h.transport.admit(model: "m", deliver: h.events.sink("y")))

        XCTAssertTrue(h.budget.snapshot.isAccountingIdle,
                      "a registration failure must not strand a reservation")
        XCTAssertEqual(h.budget.snapshot.admittedRuns, 0)
    }

    /// (8) Run lifecycle can never travel on the account-control lane.
    func testAccountLaneRefusesRunLifecycleRequests() async throws {
        let h = TransportHarness()
        let refused: [NativeCodexProtocol.Request] = [
            .textThread(model: "m"), .textTurn(threadID: "T-A", prompt: "hi"),
            .startThread, .startTurn(threadID: "T-A", prompt: "hi"),
            .interrupt(threadID: "T-A", turnID: "U-A"), .unloadTextThread(threadID: "T-A"),
        ]
        for request in refused {
            await XCTAssertThrowsErrorAsync(try await h.transport.accountRequest(request))
        }
        XCTAssertEqual(h.wire.all.count, 0, "no refused request may reach the wire")
        XCTAssertEqual(h.budget.snapshot.ordinaryRPCs, 0)
    }
    /// (3) Retirement must wait for the reply it accepted. The seam holds the
    /// writer root's own return, so what this pins is that a proof-eligible run
    /// still cannot mint a receipt while an accepted reply is unjoined. It does
    /// not independently suspend the observer task.
    func testRetirementWaitsForAnUnjoinedAcceptedReply() async throws {
        // Skip the thread/start and turn/start returns; hold the denial's root.
        let h = TransportHarness(holdReturnAfter: 2)
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A")
        try await h.bindTurn(a, thread: "T-A", turn: "U-A")
        try await h.completeTurn(a, thread: "T-A", turn: "U-A", item: "I-A", text: "done")

        // The denial is accepted, and its observer cannot return while held.
        await h.transport.consume(try Wire.serverRequest(id: "s1", thread: "T-A", call: "c"))
        await h.gate.waitUntilHeld()
        await h.transport.sealRun(a)

        let retirement = Task { try await h.transport.retire(a) }
        await h.settleQueue()
        let heldBinding = await h.transport.binding(for: a)
        XCTAssertNotNil(heldBinding,
                        "a proof-eligible run must still wait for its held controller root")

        h.gate.release()
        let receipt = try await retirement.value
        let retired = await h.transport.binding(for: a)
        XCTAssertEqual(receipt.proof, .vendorTerminal)
        XCTAssertNil(retired)
    }

    /// (b) A refused retirement leaves both the reservation and the route intact,
    /// so the same run retires successfully once its cause is resolved.
    func testARefusedRetirementLeavesTheRunFullyRetryable() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A")
        await h.transport.sealRun(a)

        await XCTAssertThrowsErrorAsync(try await h.transport.retire(a))
        let intact = await h.transport.binding(for: a)
        XCTAssertEqual(intact?.threadID, "T-A", "the route must survive a refusal")
        XCTAssertFalse(h.budget.snapshot.isAccountingIdle,
                       "the reservation must survive a refusal too")

        let baseline = h.wire.all.count
        let unsubscribe = Task { try await h.transport.unsubscribe(a) }
        let id = try await h.writtenID(after: baseline)
        await h.transport.consume(try Wire.unsubscribed(id: id))
        try await unsubscribe.value

        let receipt = try await h.transport.retire(a)
        XCTAssertEqual(receipt.proof, .neverStarted)
        XCTAssertTrue(h.budget.snapshot.isAccountingIdle)
    }

    /// (1) The unresolved bootstrap path: a run whose thread/start was never
    /// claimed must retire as one transaction, not fail because the preflight
    /// evidence was deleted before routing retirement could read it.
    func testAnUnresolvedBootstrapRetiresAsOneTransaction() async throws {
        let h = TransportHarness()
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        await h.transport.sealRun(a)

        let receipt = try await h.transport.retire(a)
        XCTAssertEqual(receipt.proof, .neverStarted)
        XCTAssertTrue(h.budget.snapshot.isAccountingIdle)
        // The route is gone and its thread identity can never be rebound.
        let binding = await h.transport.binding(for: a)
        XCTAssertNil(binding)
    }

    /// (c) A failed physical reply write is shared damage: the router, budget and
    /// every waiting response must settle with the writer, not read a flag later.
    func testAFailedReplyWriteSealsTheSharedConnection() async throws {
        let h = TransportHarness(failWritesAfter: 1)
        let a = try await h.transport.admit(model: "m", deliver: h.events.sink("A"))
        try await h.bindThread(a, thread: "T-A")

        // The denial reply is the second write, and it fails physically.
        await h.transport.consume(try Wire.serverRequest(id: "s1", thread: "T-A", call: "c"))
        await h.settleQueue()

        let failure = await h.transport.failure
        XCTAssertEqual(failure, .writeFailed)
        XCTAssertNotNil(h.router.terminalError)
        XCTAssertFalse(h.budget.isRunOpen(a))
        await XCTAssertThrowsErrorAsync(try await h.transport.startTurn(a, prompt: "again"))
    }

    // MARK: - Retirement transaction, exercised directly against the components

    private func sealedRun(_ budget: NativeCodexMultiplexedRPCBudget,
                           _ bindings: NativeCodexMultiplexedBindings) throws
        -> NativeCodexMultiplexedRPCBudget.Run {
        let run = try budget.reserveRun()
        try bindings.register(run)
        bindings.seal(run)
        return run
    }

    /// A frozen reservation refuses further issuance, including the cleanup
    /// phases a sealed reservation would otherwise still accept. That is the
    /// interleaving that used to invalidate the commit after the route was gone.
    func testAPreparedRetirementFreezesCleanupIssuanceThenCommits() throws {
        let budget = NativeCodexMultiplexedRPCBudget()
        let bindings = NativeCodexMultiplexedBindings(budget: budget)
        let run = try sealedRun(budget, bindings)
        // Sealed but not yet frozen: cleanup is legal here.
        let early = try budget.begin(.interrupt, for: run)
        budget.writerJoined(early); budget.responseResolved(early)

        let authority = try XCTUnwrap(budget.prepareRetirement(run))
        for phase in [NativeCodexMultiplexedRPCBudget.Phase.unsubscribe, .turnStart] {
            XCTAssertThrowsError(try budget.begin(phase, for: run),
                                 "a frozen reservation must issue nothing") { error in
                XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
            }
        }
        try bindings.retire(run, authority: authority)
        XCTAssertTrue(budget.commitRetirement(authority))
        XCTAssertTrue(budget.snapshot.isAccountingIdle)
    }

    /// A refused routing retirement aborts the freeze, restoring exactly the
    /// sealed cleanup-only issuance the run had, and never reopening ordinary work.
    func testARefusedBindingRetirementAbortsAndAllowsLegalCleanupRetry() throws {
        let budget = NativeCodexMultiplexedRPCBudget()
        let bindings = NativeCodexMultiplexedBindings(budget: budget)
        let run = try budget.reserveRun()
        try bindings.register(run)
        // Begin and settle the claimed handshake before closing admission.
        // An unresolved bootstrap with a claimed write still cannot retire.
        try bindings.beginThread(run)
        let start = try budget.begin(.threadStart, for: run)
        XCTAssertTrue(budget.claimWrite(start))
        budget.writerJoined(start); budget.responseResolved(start)
        bindings.seal(run)

        let authority = try XCTUnwrap(budget.prepareRetirement(run))
        XCTAssertThrowsError(try bindings.retire(run, authority: authority))
        XCTAssertTrue(budget.abortRetirement(authority))

        // Cleanup is legal again; ordinary generation stays closed by the seal.
        let cleanup = try budget.begin(.unsubscribe, for: run)
        budget.writerJoined(cleanup); budget.responseResolved(cleanup)
        XCTAssertThrowsError(try budget.begin(.turnStart, for: run)) { error in
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
        XCTAssertEqual(budget.snapshot.admittedRuns, 1, "the reservation must survive")
    }

    /// Stale and foreign tokens cannot commit, abort or duplicate a transaction,
    /// and no alternate path may remove a transaction-owned reservation.
    func testStaleForeignAndDuplicateRetirementTokensAreInert() throws {
        let budget = NativeCodexMultiplexedRPCBudget()
        let bindings = NativeCodexMultiplexedBindings(budget: budget)
        let first = try sealedRun(budget, bindings)
        let second = try sealedRun(budget, bindings)

        let authority = try XCTUnwrap(budget.prepareRetirement(first))
        XCTAssertNil(budget.prepareRetirement(first), "a second preflight must be refused")
        XCTAssertFalse(budget.retireReservation(first),
                       "no alternate path may remove a transaction-owned reservation")

        let foreign = try XCTUnwrap(budget.prepareRetirement(second))
        XCTAssertFalse(authority.identifies(second))
        XCTAssertThrowsError(try bindings.retire(second, authority: authority),
                             "a foreign authority cannot retire another run's route")

        try bindings.retire(first, authority: authority)
        XCTAssertTrue(budget.commitRetirement(authority))
        // The consumed token is inert for both operations.
        XCTAssertFalse(budget.commitRetirement(authority))
        XCTAssertFalse(budget.abortRetirement(authority))
        // The sibling transaction is untouched and still commits on its own.
        try bindings.retire(second, authority: foreign)
        XCTAssertTrue(budget.commitRetirement(foreign))
        XCTAssertTrue(budget.snapshot.isAccountingIdle)
    }

}

private func XCTAssertThrowsErrorAsync<T>(_ expression: @autoclosure () async throws -> T,
                                          file: StaticString = #filePath,
                                          line: UInt = #line) async {
    do { _ = try await expression(); XCTFail("expected a refusal", file: file, line: line) }
    catch {}
}

private enum Wire {
    static func threadResult(id: Int, thread: String, model: String = "m") throws -> Data {
        try NativeCodexProtocol.encode(["id": id, "result": [
            "thread": ["id": thread, "ephemeral": true], "model": model,
            "approvalPolicy": "never", "runtimeWorkspaceRoots": [],
            "sandbox": ["type": "readOnly", "networkAccess": false]]])
    }
    static func turnResult(id: Int, turn: String) throws -> Data {
        try NativeCodexProtocol.encode(["id": id, "result": ["turn": ["id": turn, "status": "inProgress"]]])
    }
    static func threadStarted(_ thread: String) throws -> Data {
        try NativeCodexProtocol.encode(["method": "thread/started", "params": ["thread": ["id": thread]]])
    }
    static func turnStarted(thread: String, turn: String) throws -> Data {
        try NativeCodexProtocol.encode(["method": "turn/started",
            "params": ["threadId": thread, "turn": ["id": turn, "status": "inProgress"]]])
    }
    static func warning(thread: String) throws -> Data {
        try NativeCodexProtocol.encode(["method": "warning",
            "params": ["threadId": thread, "message": "bounded and discarded"]])
    }
    static func itemStarted(thread: String, turn: String, item: String) throws -> Data {
        try NativeCodexProtocol.encode(["method": "item/started",
            "params": ["threadId": thread, "turnId": turn,
                       "item": ["id": item, "type": "agentMessage", "text": ""]]])
    }
    static func delta(thread: String, turn: String, item: String, text: String) throws -> Data {
        try NativeCodexProtocol.encode(["method": "item/agentMessage/delta",
            "params": ["threadId": thread, "turnId": turn, "itemId": item, "delta": text]])
    }
    static func itemCompleted(thread: String, turn: String, item: String, text: String) throws -> Data {
        try NativeCodexProtocol.encode(["method": "item/completed",
            "params": ["threadId": thread, "turnId": turn,
                       "item": ["id": item, "type": "agentMessage", "text": text]]])
    }
    static func turnCompleted(thread: String, turn: String, item: String, text: String) throws -> Data {
        try NativeCodexProtocol.encode(["method": "turn/completed",
            "params": ["threadId": thread, "turn": ["id": turn, "status": "completed",
                                                    "items": [["type": "agentMessage", "id": item, "text": text]]]]])
    }
    static func error(thread: String, turn: String, info: Any, message: String, willRetry: Bool) throws -> Data {
        try NativeCodexProtocol.encode(["method": "error", "params": ["threadId": thread, "turnId": turn, "willRetry": willRetry,
            "error": ["message": message, "codexErrorInfo": info, "additionalDetails": message]]])
    }
    static func unsubscribed(id: Int) throws -> Data {
        try NativeCodexProtocol.encode(["id": id, "result": ["status": "unsubscribed"]])
    }
    static func serverRequest(id: String, thread: String, call: String) throws -> Data {
        try NativeCodexProtocol.encode(["id": id, "method": "tool/call",
            "params": ["threadId": thread, "callId": call]])
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(String, NativeCodexTextEvent)] = []
    func sink(_ label: String) -> @Sendable (NativeCodexTextEvent) -> Bool {
        { [self] event in lock.withLock { entries.append((label, event)) }; return true }
    }
    /// A consumer that can accept no further output.
    func refusing(_ label: String) -> @Sendable (NativeCodexTextEvent) -> Bool {
        { [self] event in lock.withLock { entries.append((label, event)) }; return false }
    }
    func events(_ label: String) -> [NativeCodexTextEvent] {
        lock.withLock { entries.filter { $0.0 == label }.map(\.1) }
    }
}

/// Holds the first writer root inside its return hook, so a following job stays
/// accepted but unclaimed. This is an ordering seam, never a timed wait.
private actor ReturnGate {
    private let active: Bool
    private var skip: Int
    private var held = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var observers: [CheckedContinuation<Void, Never>] = []

    init(active: Bool, skip: Int = 0) { self.active = active; self.skip = skip }

    func holdOnce() async {
        guard active, !held else { return }
        if skip > 0 { skip -= 1; return }
        held = true
        observers.forEach { $0.resume() }; observers = []
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    nonisolated func release() { Task { await self.open() } }

    private func open() {
        released = true
        waiters.forEach { $0.resume() }; waiters = []
    }

    func waitUntilHeld() async {
        guard active, !held else { return }
        await withCheckedContinuation { observers.append($0) }
    }
}

private final class WireLog: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data] = []
    private var countWaiters: [UUID: (count: Int, continuation: CheckedContinuation<Void, Error>)] = [:]
    var all: [Data] { lock.withLock { frames } }
    var count: Int { lock.withLock { frames.count } }
    func write(_ data: Data) throws {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            frames.append(data)
            let satisfied = countWaiters.filter { frames.count >= $0.value.count }
            for id in satisfied.keys { countWaiters.removeValue(forKey: id) }
            return satisfied.map { $0.value.continuation }
        }
        for continuation in ready { continuation.resume() }
    }
    func waitForCount(_ count: Int) async throws {
        let id = UUID()
        try await withCheckedThrowingContinuation { continuation in
            let alreadyWritten = lock.withLock { () -> Bool in
                if frames.count >= count { return true }
                countWaiters[id] = (count, continuation)
                return false
            }
            if alreadyWritten { continuation.resume(); return }
            // A real elapsed deadline, rather than a scheduler-yield count,
            // keeps the test deterministic when writes run on detached tasks.
            Task.detached { [self] in
                try? await Task.sleep(for: .seconds(3))
                let pending = lock.withLock { countWaiters.removeValue(forKey: id) }
                pending?.continuation.resume(throwing: NativeCodexTransportError.timedOut)
            }
        }
    }
    func id(at index: Int) throws -> Int {
        let object = try JSONSerialization.jsonObject(with: all[index]) as? [String: Any]
        guard let value = object?["id"] as? Int else { throw NativeCodexTransportError.malformedFrame }
        return value
    }
}

private struct TransportHarness {
    let budget = NativeCodexMultiplexedRPCBudget()
    let events = EventLog()
    let wire: WireLog
    let writer: NativeCodexMultiplexedWriter
    let router: NativeCodexMultiplexedResponseRouter
    let bindings: NativeCodexMultiplexedBindings
    let transport: NativeCodexMultiplexedTransport
    let gate: ReturnGate

    init(holdReturnAfter: Int? = nil, failWritesAfter: Int = .max) {
        let log = WireLog(); wire = log
        let gate = ReturnGate(active: holdReturnAfter != nil, skip: holdReturnAfter ?? 0)
        self.gate = gate
        writer = .init(write: { frame in
            guard log.count < failWritesAfter else { throw NativeCodexTransportError.writeFailed }
            try log.write(frame)
        }, didReturnBody: { await gate.holdOnce() })
        router = .init(budget: budget, writer: writer)
        bindings = .init(budget: budget)
        transport = .init(budget: budget, writer: writer, router: router, bindings: bindings)
    }

    /// Let every queued writer root reach its own completion. This yields; it
    /// never sleeps, so it cannot mask a race by waiting longer.
    func settleQueue() async {
        for _ in 0..<200 { await Task.yield() }
    }

    /// `baseline` must be read before the writing task is created.
    func writtenID(after baseline: Int) async throws -> Int {
        try await wire.waitForCount(baseline + 1)
        return try wire.id(at: baseline)
    }

    func bindThread(_ run: NativeCodexMultiplexedRPCBudget.Run, thread: String,
                    before: [Data] = []) async throws {
        let baseline = wire.all.count
        let task = Task { try await transport.startThread(run) }
        let id = try await writtenID(after: baseline)
        for frame in before { await transport.consume(frame) }
        await transport.consume(try Wire.threadResult(id: id, thread: thread))
        try await task.value
    }

    func bindTurn(_ run: NativeCodexMultiplexedRPCBudget.Run, thread: String,
                  turn: String) async throws {
        let baseline = wire.all.count
        let task = Task { try await transport.startTurn(run, prompt: "hello") }
        let id = try await writtenID(after: baseline)
        await transport.consume(try Wire.turnResult(id: id, turn: turn))
        try await task.value
        await transport.consume(try Wire.turnStarted(thread: thread, turn: turn))
    }

    func completeTurn(_ run: NativeCodexMultiplexedRPCBudget.Run, thread: String, turn: String,
                      item: String, text: String) async throws {
        await transport.consume(try Wire.itemStarted(thread: thread, turn: turn, item: item))
        await transport.consume(try Wire.delta(thread: thread, turn: turn, item: item, text: text))
        await transport.consume(try Wire.itemCompleted(thread: thread, turn: turn, item: item, text: text))
        await transport.consume(try Wire.turnCompleted(thread: thread, turn: turn, item: item, text: text))
    }
}
