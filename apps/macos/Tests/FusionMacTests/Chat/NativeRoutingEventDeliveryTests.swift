import XCTest
@testable import FusionMac

@MainActor final class NativeRoutingEventDeliveryTests: XCTestCase {
    func testPausedConsumerRetainsEveryUTF8ByteAndTerminal() async throws {
        let pieces = (0..<300).map { $0.isMultiple(of: 2) ? "e\u{301}" : "🦊" }
        let text = pieces.joined()
        let (prepared, stream) = try makeRun(events: [.accepted] + pieces.map(NativeRuntimeEvent.delta)
            + [.completed(text: text, finishReason: "stop", usage: nil)])
        try await waitForProducer(prepared)
        var result = "", completed = ""
        for try await event in stream {
            switch event {
            case .delta(let part): result += part
            case .completed(let text, _, _): completed = text
            default: break
            }
        }
        XCTAssertEqual(Array(result.utf8), Array(text.utf8))
        XCTAssertEqual(Array(completed.utf8), Array(text.utf8))
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testPausedSummaryStillVerifiesDeltasAgainstTerminal() async throws {
        let text = String(repeating: "x", count: 300)
        let (prepared, stream) = try makeRun(events: [.accepted]
            + (0..<300).map { _ in .delta("x") }
            + [.completed(text: text, finishReason: "stop", usage: nil)])
        try await waitForProducer(prepared)
        var accumulator = NativeChatSummaryResponseAccumulator()
        for try await event in stream { try accumulator.accept(event) }
        XCTAssertEqual(try accumulator.finish(), text)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testCoalescingNeverCrossesControlEvents() async throws {
        let first = String(repeating: "a", count: 160), second = String(repeating: "b", count: 160)
        let controls: [NativeRuntimeEvent] = [.toolActivity(toolName: "readFile", path: "fixture.txt"),
            .workspaceToolActivity(toolName: "readFile", path: "fixture.txt", usedCalls: 1, remainingCalls: 3),
            .toolReceiptDelivered]
        let terminal = NativeRuntimeEvent.completed(text: first + second, finishReason: "stop", usage: nil)
        let (prepared, stream) = try makeRun(events: [.accepted] + first.map { .delta(String($0)) }
            + controls + second.map { .delta(String($0)) } + [terminal])
        try await waitForProducer(prepared)
        var received: [NativeRuntimeEvent] = []
        for try await event in stream { received.append(event) }
        XCTAssertEqual(received, [.accepted, .delta(first)] + controls + [.delta(second), terminal])
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testFailureBeforeCompletionKeepsAnExactPrefix() async throws {
        let prefix = String(repeating: "é", count: 300)
        let failure = NativeRuntimeError.runtimeFailure(code: "provider-unreachable", message: "")
        let (prepared, stream) = try makeRun(events: [.accepted] + prefix.map { .delta(String($0)) }, failure: failure)
        try await waitForProducer(prepared)
        var received = ""
        do {
            for try await event in stream {
                if case .delta(let value) = event { received += value }
                if case .completed = event { XCTFail("Failure was turned into completion") }
            }
            XCTFail("Missing failure")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, failure) }
        XCTAssertEqual(Array(received.utf8), Array(prefix.utf8))
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testControlOverflowIsDistinctAndDoesNotDropPreviouslyQueuedReceipts() async throws {
        let events = (0...NativeRuntimeProtocolV1.maximumBufferedEvents).map { _ in NativeRuntimeEvent.toolReceiptDelivered }
        let (prepared, stream) = try makeRun(events: events)
        try await waitForProducer(prepared)
        var received = 0
        do {
            for try await event in stream { XCTAssertEqual(event, .toolReceiptDelivered); received += 1 }
            XCTFail("Missing control overflow")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, NativeRuntimeEventRelay.overflow)
            XCTAssertNotEqual(error.localizedDescription, NativeRuntimeError.outputTooLarge.localizedDescription)
        }
        XCTAssertEqual(received, NativeRuntimeProtocolV1.maximumBufferedEvents)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testRealOversizedTextStillRefuses() async throws {
        let (prepared, stream) = try makeRun(events: [.accepted,
            .delta(String(repeating: "x", count: NativeRuntimeProtocolV1.maximumOutputBytes + 1))])
        try await waitForProducer(prepared)
        var received: [NativeRuntimeEvent] = []
        do {
            for try await event in stream { received.append(event) }
            XCTFail("Oversized text accepted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .outputTooLarge) }
        XCTAssertEqual(received, [.accepted])
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testQueuedTextBoundCountsTerminalCopy() throws {
        let relay = NativeRuntimeEventRelay()
        let maximum = String(repeating: "x", count: NativeRuntimeProtocolV1.maximumOutputBytes)
        try relay.yield(.delta(maximum))
        try relay.yield(.completed(text: maximum, finishReason: "stop", usage: nil))
        XCTAssertThrowsError(try relay.yield(.delta("x"))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, NativeRuntimeEventRelay.overflow)
        }
    }

    func testConsumerCancellationWakesWaiterAndSealsLateDelivery() async throws {
        let relay = NativeRuntimeEventRelay()
        let cancelled = expectation(description: "exact producer cancelled once")
        cancelled.assertForOverFulfill = true
        let stream = relay.stream { cancelled.fulfill() }
        let entered = expectation(description: "consumer received initial event")
        try relay.yield(.accepted)
        let consumer = Task {
            do {
                for try await event in stream {
                    XCTAssertEqual(event, .accepted)
                    entered.fulfill()
                }
                XCTFail("Cancellation lost")
            } catch { XCTAssertTrue(error is CancellationError || error as? NativeRuntimeError == .cancelled) }
        }
        await fulfillment(of: [entered], timeout: 2)
        consumer.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        await consumer.value
        XCTAssertThrowsError(try relay.yield(.delta("late")))
    }

    func testCancellationBeforeResumingQueuedEventDoesNotPublish() async throws {
        let relay = NativeRuntimeEventRelay()
        let cancelled = expectation(description: "cancelled stream")
        let stream = relay.stream { cancelled.fulfill() }
        try relay.yield(.delta("must not publish"))
        // MainActor task cannot start until this synchronous cancellation has occurred.
        let consumer = Task {
            do {
                for try await _ in stream { XCTFail("Cancelled consumer received queued data") }
            } catch { XCTAssertTrue(error is CancellationError || error as? NativeRuntimeError == .cancelled) }
        }
        consumer.cancel()
        await consumer.value
        await fulfillment(of: [cancelled], timeout: 2)
    }

    func testAbandonedUnconsumedStreamCancelsProducer() {
        let relay = NativeRuntimeEventRelay()
        let cancelled = expectation(description: "abandoned stream cancelled")
        var stream: AsyncThrowingStream<NativeRuntimeEvent, Error>? = relay.stream { cancelled.fulfill() }
        XCTAssertNotNil(stream)
        stream = nil
        wait(for: [cancelled], timeout: 2)
        XCTAssertThrowsError(try relay.yield(.accepted))
    }

    func testLegacyRoutingAlsoPreservesBurstAndTerminal() async throws {
        let text = String(repeating: "z", count: 300)
        let runtime = RoutingBurstFixture(events: [.accepted] + text.map { .delta(String($0)) }
            + [.completed(text: text, finishReason: "stop", usage: nil)])
        let router = NativeProviderRoutingRuntime(local: runtime, resolve: { _, _ in runtime })
        let request = try NativeRuntimeGenerateRequest(prompt: "synthetic", provider: .developerDefault)
        var accumulator = NativeChatSummaryResponseAccumulator()
        for try await event in router.events(for: request) { try accumulator.accept(event) }
        XCTAssertEqual(try accumulator.finish(), text)
    }

    private func makeRun(events: [NativeRuntimeEvent], failure: NativeRuntimeError? = nil) throws
        -> (NativePreparedRuntimeRun, AsyncThrowingStream<NativeRuntimeEvent, Error>) {
        let runtime = RoutingBurstFixture(events: events, failure: failure)
        let router = NativeProviderRoutingRuntime(local: runtime, resolve: { _, _ in runtime })
        let request = try NativeRuntimeGenerateRequest(prompt: "synthetic", provider: .developerDefault)
        let prepared = try router.prepareRun(for: request, toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)
        return (prepared, prepared.events())
    }

    private func waitForProducer(_ prepared: NativePreparedRuntimeRun) async throws {
        for _ in 0..<2_000 {
            if await prepared.cleanup(.finish) == .settled { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("The exact forwarding producer did not settle")
        prepared.requestCancellation()
        throw CancellationError()
    }
}

/// An already-validated, finite source isolates the router's outer queue.
private struct RoutingBurstFixture: NativeChatRuntime {
    let events: [NativeRuntimeEvent]
    var failure: NativeRuntimeError? = nil
    func prepareRun(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?, workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        NativePreparedRuntimeRun(requestID: request.requestID,
            start: { events(for: request) }, cancel: {}, cleanup: { _ in .settled }, acknowledge: { true })
    }
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish(throwing: failure)
        }
    }
    func cancel(requestID: String) async {}
}
