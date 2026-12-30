import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeRuntimeProcessSupervisorTests: XCTestCase {
    func test77A3ReplyDeltaAndFinalTextUseOneSeparatorAfterTool() async throws {
        for (mode, first, second) in [("reply-with-tool", "A.", "\n\nB"),
                                      ("reply-without-tool", "A.", "B"),
                                      ("reply-with-tool-after-newline", "A.\n", "B")] {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let workspace: NativeWorkspaceConfiguration?
            let handler: NativeWorkspaceToolHandler?
            if mode == "reply-without-tool" {
                workspace = nil; handler = nil
            } else {
                let grant = try NativeWorkspaceConfiguration(grantID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                    tools: ["listDirectory"])
                workspace = grant
                let fence = NativeWorkspacePublicationFence(configuration: grant)
                handler = { call, _ in
                    XCTAssertEqual(call.toolName, "listDirectory")
                    return .init(success: true, output: "Synthetic listing", publicationFence: fence)
                }
            }
            let generated = try NativeRuntimeGenerateRequest(requestID: mode, prompt: "Use synthetic data",
                provider: .developerDefault, workspace: workspace)
            var answerEvents: [NativeRuntimeEvent] = []
            for try await event in supervisor.events(for: generated, toolHandler: handler) {
                switch event {
                case .delta, .reasoningDelta, .completed: answerEvents.append(event)
                default: break
                }
            }
            XCTAssertEqual(answerEvents, [.delta(first), .reasoningDelta("Thought"), .delta(second), .delta("."),
                .completed(text: first + second + ".", finishReason: "stop", usage: nil)], mode)
            try await fixture.waitForChildLifetimeRelease()
        }
    }

    func testAuthenticatedInvalidToolCallsAreRecordedWithoutStoppingTurn() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "invalid-tool-calls")
        defer { fixture.remove() }
        let diagnostics = NativeInvalidToolCallStore()
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator, invalidToolCalls: diagnostics)
        var events: [NativeRuntimeEvent] = []
        for try await event in supervisor.events(for: try request("invalid-tool-calls")) { events.append(event) }
        XCTAssertEqual(events, [.accepted, .delta("Answer"),
            .completed(text: "Answer", finishReason: "stop", usage: nil)])
        XCTAssertEqual(diagnostics.records.map(\.reason), [.invalidJSON, .unknownTool, .invalidArguments])
        XCTAssertEqual(diagnostics.records.map(\.preview), [#"{"x":x}"#, "[x]", "{x}"])
        try await fixture.waitForChildLifetimeRelease()
    }

    func testAuthenticatedReasoningDeltasStaySeparateAndShareOutputLimit() async throws {
        for mode in ["reasoning-success", "reasoning-overflow"] {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            var events: [NativeRuntimeEvent] = []
            do {
                for try await event in supervisor.events(for: try request(mode)) { events.append(event) }
                XCTAssertEqual(mode, "reasoning-success")
                XCTAssertEqual(events, [.accepted, .reasoningDelta("Thought"), .delta("Answer"),
                    .completed(text: "Answer", finishReason: "stop", usage: nil)])
            } catch {
                XCTAssertEqual(mode, "reasoning-overflow")
                XCTAssertEqual(error as? NativeRuntimeError, .outputTooLarge)
            }
            try await fixture.waitForChildLifetimeRelease()
        }
    }

    func testConnectivityPreflightBlocksGenerationAndCancelsBeforeChildLaunch() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "success-with-lifetime")
        defer { fixture.remove() }
        let connection = FakeLocalNetworkProbeConnection(.denied)
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator,
            localNetworkProbe: .init(factory: { _, _ in connection }))
        let request = try request("cancel-connectivity")
        let ticket = try supervisor.reserveRun(requestID: request.requestID)
        let producer = Task { () -> NativeRuntimeError? in
            do { for try await _ in supervisor.events(for: request, ticket: ticket) {} }
            catch { return error as? NativeRuntimeError }
            return nil
        }
        for _ in 0..<100 where connection.snapshot().started == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(connection.snapshot().started, 1)
        // The actor remains exclusive while waiting, with no child to retire.
        do {
            for try await _ in supervisor.events(for: try self.request("during-connectivity")) {}
            XCTFail("A second run entered during connectivity preflight")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .busy) }
        ticket.requestCancellation()
        let before = await ticket.cleanup(.cancel)
        XCTAssertEqual(before, .pending)
        XCTAssertFalse(ticket.acknowledgeCleanup())
        connection.emit(.ready)
        let failure = await producer.value
        XCTAssertEqual(failure, .cancelled)
        for _ in 0..<100 where !ticket.acknowledgeCleanup() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ticket.acknowledgeCleanup())
        XCTAssertEqual(connection.snapshot().cancelled, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.lifetimeMarker.path))
    }

    func testAuthenticatedGenerateWriteStarvationFailsBoundedlyAndLeavesActorUsable() async throws {
        let starved = try NativeRuntimePythonFixture(mode: "stdin-starvation")
        let successor = try NativeRuntimePythonFixture(mode: "success-with-lifetime")
        let locator = NativeRuntimeSequenceLocator([starved.location, successor.location])
        let supervisor = NativeRuntimeProcessSupervisor(locator: locator)
        // Control scalars expand to JSON escapes before the authenticated
        // envelope is base64 encoded. This valid workspace conversation is
        // well above Darwin's maximum dynamically expanded pipe capacity.
        let (request, widestFrame) = try starvationWorkspaceRequest()
        try NativeRuntimeWireCodec.preflight(request)
        XCTAssertGreaterThan(widestFrame.count, 262_144)
        XCTAssertLessThanOrEqual(widestFrame.count, NativeRuntimeProtocolV3.maximumRequestFrameBytes + 1)
        addTeardownBlock {
            await supervisor.cancel(requestID: request.requestID)
            await supervisor.cancel(requestID: "after-starvation")
            defer { starved.remove(); successor.remove() }
            try await starved.waitForChildLifetimeRelease()
            try await successor.waitForChildLifetimeRelease()
        }

        let handlerCalls = NativeRuntimeCountProbe()
        let inertHandler: NativeWorkspaceToolHandler = { _, _ in
            handlerCalls.increment()
            return .init(success: false, output: "The starvation fixture must not request a tool.")
        }

        let producerDone = expectation(description: "starved authenticated producer returned")
        let producerError = NativeRuntimeErrorProbe()
        Task {
            do { for try await _ in supervisor.events(for: request, toolHandler: inertHandler) {} }
            catch { producerError.set(error as? NativeRuntimeError) }
            producerDone.fulfill()
        }

        try await waitForFile(starved.starvationMarker)
        XCTAssertEqual(try String(contentsOf: starved.starvationMarker, encoding: .utf8), "1024")
        XCTAssertFalse(try starved.childLifetimeReleased())
        let starvationObserved = ContinuousClock.now

        // This unrelated actor command is issued only after the child proves it
        // consumed a generate-frame prefix and stopped reading. The actor may
        // wait for the writer's bounded attempt, but it must remain bounded.
        let actorProbeDone = expectation(description: "supervisor actor remained responsive")
        let actorProbeStarted = ContinuousClock.now
        Task {
            await supervisor.cancel(requestID: "unrelated-starvation-probe")
            actorProbeDone.fulfill()
        }
        await fulfillment(of: [actorProbeDone], timeout: 3)
        XCTAssertLessThan(actorProbeStarted.duration(to: .now), .seconds(3))

        await fulfillment(of: [producerDone], timeout: 3)
        XCTAssertLessThan(starvationObserved.duration(to: .now), .seconds(3))
        XCTAssertEqual(producerError.value, .writeFailed)
        XCTAssertEqual(handlerCalls.value, 0)

        // Void cancellation is only an actor-liveness check here. Physical child
        // exit/reaping is deliberately left to the cleanup-owner test slice.
        let cancelDone = expectation(description: "post-failure cancellation returned")
        let cancelStarted = ContinuousClock.now
        Task {
            await supervisor.cancel(requestID: request.requestID)
            cancelDone.fulfill()
        }
        await fulfillment(of: [cancelDone], timeout: 3)
        XCTAssertLessThan(cancelStarted.duration(to: .now), .seconds(3))

        let next = try self.request("after-starvation")
        let successorDone = expectation(description: "successor request returned")
        let successorEvents = NativeRuntimeEventProbe()
        Task {
            do {
                for try await event in supervisor.events(for: next) { successorEvents.append(event) }
            } catch { successorEvents.setError(error as? NativeRuntimeError) }
            successorDone.fulfill()
        }
        await fulfillment(of: [successorDone], timeout: 3)
        XCTAssertNil(successorEvents.error)
        XCTAssertEqual(successorEvents.events.last,
            .completed(text: "Hello", finishReason: "stop",
                       usage: try NativeRuntimeTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 19)))

        // The stream failure above is the producer-settlement assertion. This
        // separate exact lifetime lock proves this fixture child exited; it
        // deliberately makes no claim about waitpid ownership or physical reap.
        try await starved.waitForChildLifetimeRelease()
    }

    func testAuthenticatedGenerateWriteStarvationCancelledByExactPreparedRunReportsCancellation() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "stdin-starvation")
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let (request, widestFrame) = try starvationWorkspaceRequest()
        try NativeRuntimeWireCodec.preflight(request)
        XCTAssertGreaterThan(widestFrame.count, 262_144)
        let handlerCalls = NativeRuntimeCountProbe()
        let prepared = try supervisor.prepareRun(
            for: request,
            toolHandler: { _, _ in
                handlerCalls.increment()
                return .init(success: false, output: "The starvation fixture must not request a tool.")
            },
            subscriptionBinding: nil,
            workspaceBinding: nil
        )
        addTeardownBlock {
            prepared.requestCancellation()
            _ = await prepared.cleanup(.cancel)
            defer { fixture.remove() }
            try await fixture.waitForChildLifetimeRelease()
        }

        let producerDone = expectation(description: "cancelled authenticated producer returned")
        let producerError = NativeRuntimeErrorProbe()
        let producerReturns = NativeRuntimeCountProbe()
        let producer = Task {
            do { for try await _ in prepared.events() {} }
            catch { producerError.set(error as? NativeRuntimeError) }
            producerReturns.increment()
            producerDone.fulfill()
        }

        try await waitForFile(fixture.starvationMarker)
        XCTAssertEqual(try String(contentsOf: fixture.starvationMarker, encoding: .utf8), "1024")
        XCTAssertFalse(try fixture.childLifetimeReleased())

        // The authenticated child has consumed a prefix and stopped reading, so
        // this exact synchronous reservation cancellation races the blocked write.
        prepared.requestCancellation()
        await fulfillment(of: [producerDone], timeout: 3)
        guard producerReturns.value == 1 else { throw NativeRuntimeStarvationTestError.timedOut }
        await producer.value
        XCTAssertEqual(producerError.value, .cancelled)
        XCTAssertEqual(handlerCalls.value, 0)

        try await fixture.waitForChildLifetimeRelease()
        try await waitForPreparedCleanup(prepared, .cancel, expected: .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testImmediateCleanExitPreservesAllAuthenticatedFinalOutput() async throws {
        let expected = String(repeating: "x", count: 65_536)
        for index in 0..<3 {
            let fixture = try NativeRuntimePythonFixture(mode: "immediate-exit-success")
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let request = try request("immediate-exit-\(index)")
            addTeardownBlock {
                await supervisor.cancel(requestID: request.requestID)
                defer { fixture.remove() }
                try await fixture.waitForChildLifetimeRelease()
            }
            var events: [NativeRuntimeEvent] = []

            for try await event in supervisor.events(for: request) {
                events.append(event)
            }

            XCTAssertEqual(events, [
                .accepted,
                .delta(expected),
                .completed(text: expected, finishReason: "stop", usage: nil),
            ])
            try await fixture.waitForChildLifetimeRelease()
        }
    }

    func testV2EncodedPreflightRefusesBeforeLaunchingChild() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "success"); defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try NativeRuntimeGenerateRequest(prompt: String(repeating: "🪐", count: 16_000), provider: .developerDefault)
        do {
            for try await _ in supervisor.events(for: request) { XCTFail("Oversized request emitted an event") }
            XCTFail("Oversized request admitted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .frameTooLarge) }
        XCTAssertFalse(fixture.wasLaunched)
    }

    func testV2TypedProposalsAreTerminalOnlyAndPreserveEmptyCreate() async throws {
        for mode in ["proposal-replace", "proposal-create"] {
            let fixture = try NativeRuntimePythonFixture(mode: mode); defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let context = try NativeRuntimeFileAssistance(contextID: "12345678-1234-1234-1234-123456789abc",
                mode: mode == "proposal-create" ? .create : .replace,
                displayName: mode == "proposal-create" ? nil : "file.swift", text: mode == "proposal-create" ? nil : "before")
            let request = try NativeRuntimeGenerateRequest(requestID: mode, prompt: "propose", provider: .developerDefault, fileAssistance: context)
            var events: [NativeRuntimeEvent] = []
            for try await event in supervisor.events(for: request) { events.append(event) }
            XCTAssertEqual(events.count, 2)
            guard case .fileProposal(let text, let reason, _, let proposal) = events.last else { return XCTFail("Missing typed terminal") }
            XCTAssertEqual(text, ""); XCTAssertEqual(reason, "tool-calls"); XCTAssertTrue(proposal.matches(context))
            XCTAssertEqual(Array(proposal.text.utf8), Array((mode == "proposal-create" ? "" : "\u{FEFF}after\r\n").utf8))
        }
    }

    func testV2ForeignMalformedEarlyUnrequestedAndTruncatedProposalsFailClosed() async throws {
        for mode in ["proposal-no-context", "proposal-foreign-context", "proposal-wrong-mode", "proposal-extra-key", "proposal-null", "proposal-length", "proposal-early"] {
            let fixture = try NativeRuntimePythonFixture(mode: mode); defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let context = try NativeRuntimeFileAssistance(contextID: "12345678-1234-1234-1234-123456789abc", mode: .replace, displayName: "file.swift", text: "before")
            let request = try NativeRuntimeGenerateRequest(requestID: mode, prompt: "propose", provider: .developerDefault,
                fileAssistance: mode == "proposal-no-context" ? nil : context)
            do {
                for try await event in supervisor.events(for: request) {
                    if case .fileProposal = event { XCTFail("Unexpected applicable terminal: \(mode)") }
                }
                XCTFail("Accepted bad proposal: \(mode)")
            } catch { XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse, mode) }
        }
    }

    func testV2CancellationAndExplanationLimitRefuseProposalDelivery() async throws {
        for mode in ["proposal-cancel-delayed", "proposal-explanation-big"] {
            let fixture = try NativeRuntimePythonFixture(mode: mode); defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let request = try NativeRuntimeGenerateRequest(requestID: mode, prompt: "propose", provider: .developerDefault,
                fileAssistance: NativeRuntimeFileAssistance(contextID: "12345678-1234-1234-1234-123456789abc", mode: .replace, displayName: "file.swift", text: "before"))
            do {
                for try await event in supervisor.events(for: request) {
                    if event == .accepted, mode == "proposal-cancel-delayed" { await supervisor.cancel(requestID: request.requestID) }
                    if case .fileProposal = event { XCTFail("Late proposal delivered") }
                }
                XCTFail("Expected refusal")
            } catch { XCTAssertEqual(error as? NativeRuntimeError, mode == "proposal-cancel-delayed" ? .cancelled : .outputTooLarge) }
        }
    }

    func testV2UnknownToolOrCapabilityFailsBeforePromptSubmission() async throws {
        for mode in ["unknown-tool", "extra-capability"] {
            let fixture = try NativeRuntimePythonFixture(mode: mode); defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            do { for try await _ in supervisor.events(for: try request(mode)) {}; XCTFail("Unsafe capability accepted") }
            catch { XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities) }
        }
    }

    func testPolicyRequestRefusesUnadvertisedRuntimeBeforeGenerateTransmission() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "context-policy-unsupported")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let policy = try NativeRuntimeContextPolicy(resolution: NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .advertised), purpose: .conversation
        ))
        let request = try NativeRuntimeGenerateRequest(
            requestID: "policy-unsupported", prompt: "continue", provider: .developerDefault,
            maximumOutputTokens: 8_192, contextPolicy: policy
        )
        do {
            for try await _ in supervisor.events(for: request) {}
            XCTFail("A runtime without context-policy support accepted the request")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .unsupportedContextPolicy)
        }
        try await fixture.waitForChildLifetimeRelease()
        XCTAssertTrue(fixture.observedPostReadyEOF)
        XCTAssertEqual(try fixture.postReadyBytes(), Data())
    }

    func testTurnOutputBudgetRequiresAuthenticatedSupportBeforeGenerate() async throws {
        for mode in ["turn-budget-legacy", "turn-budget-wrong-version"] {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let request = try NativeRuntimeGenerateRequest(requestID: mode, prompt: "continue",
                provider: .developerDefault, maximumTurnOutputTokens: 32_768)
            do {
                for try await _ in supervisor.events(for: request) {}
                XCTFail("Unsupported turn budget reached generate", file: #filePath, line: #line)
            } catch {
                XCTAssertEqual(error as? NativeRuntimeError, .unsupportedTurnOutputBudget)
            }
            try await fixture.waitForChildLifetimeRelease()
            XCTAssertTrue(fixture.observedPostReadyEOF)
            XCTAssertEqual(try fixture.postReadyBytes(), Data())
        }
    }

    func testTurnOutputBudgetSupportTransmitsRequestAndLegacyUnbudgetedStillWorks() async throws {
        for mode in ["turn-budget-supported", "turn-budget-legacy"] {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let request = try NativeRuntimeGenerateRequest(requestID: mode, prompt: "continue",
                provider: .developerDefault,
                maximumTurnOutputTokens: mode == "turn-budget-supported" ? 32_768 : nil)
            var events: [NativeRuntimeEvent] = []
            for try await event in supervisor.events(for: request) { events.append(event) }
            XCTAssertEqual(events.first, .accepted)
            XCTAssertEqual(events.last, .completed(text: "Hello", finishReason: "stop", usage: nil))
            try await fixture.waitForChildLifetimeRelease()
            XCTAssertFalse(try fixture.postReadyBytes().isEmpty)
        }
    }

    func testMalformedTurnOutputBudgetAdvertisementFailsBeforeGenerate() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "turn-budget-extra-key")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try NativeRuntimeGenerateRequest(requestID: "turn-budget-extra-key", prompt: "continue",
            provider: .developerDefault, maximumTurnOutputTokens: 32_768)
        do {
            for try await _ in supervisor.events(for: request) {}
            XCTFail("Malformed turn budget advertisement accepted")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities)
        }
        try await fixture.waitForChildLifetimeRelease()
        XCTAssertTrue(fixture.observedPostReadyEOF)
        XCTAssertEqual(try fixture.postReadyBytes(), Data())
    }

    func testAdvertisedContextPolicyRequestIsTransmittedAndCompletes() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "context-policy-success")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let policy = try NativeRuntimeContextPolicy(resolution: NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .fallback), purpose: .summary
        ))
        let request = try NativeRuntimeGenerateRequest(
            requestID: "policy-supported", prompt: "continue", provider: .developerDefault,
            maximumOutputTokens: 2_048, contextPolicy: policy
        )
        var events: [NativeRuntimeEvent] = []
        for try await event in supervisor.events(for: request) { events.append(event) }
        XCTAssertEqual(events, [
            .accepted, .delta("Hel"), .delta("lo"),
            .contextSettled(try NativeRuntimeContextSettlement(charges: [], cleanupConfirmed: true)),
            .completed(text: "Hello", finishReason: "stop", usage: nil),
        ])
        try await fixture.waitForChildLifetimeRelease()
        XCTAssertFalse(try fixture.postReadyBytes().isEmpty)
    }

    func testLiveProvenExpandedRequestIsActuallyTransmittedAndCompletes() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "context-policy-expanded-success")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let proof = try NativeModelContextLiveProof(
            kind: .ollama,
            baseURL: NativeLocalModelProvider.developerDefault.baseUrl,
            modelID: NativeLocalModelProvider.developerDefault.modelId,
            serverObservedInputTokens: 122_880,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let capacity = NativeModelContextCapacity(limit: 131_072, provenance: .manual).applying(
            liveProof: proof,
            kind: .ollama,
            baseURL: NativeLocalModelProvider.developerDefault.baseUrl,
            modelID: NativeLocalModelProvider.developerDefault.modelId
        )
        let resolution = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation, providerMaximumOutputTokens: 8_192)
        let request = try NativeRuntimeGenerateRequest(
            requestID: "policy-expanded-supported",
            prompt: String(repeating: "x", count: 80_000),
            provider: .developerDefault,
            maximumOutputTokens: resolution.maximumOutputTokens,
            contextPolicy: NativeRuntimeContextPolicy(resolution: resolution),
            expandedFrameAuthorization: try NativeRuntimeExpandedFrameAuthorization.liveProven(
                resolution: resolution,
                provider: .developerDefault
            )
        )

        var events: [NativeRuntimeEvent] = []
        for try await event in supervisor.events(for: request) { events.append(event) }

        XCTAssertEqual(events, [
            .accepted, .delta("Hel"), .delta("lo"),
            .contextSettled(try NativeRuntimeContextSettlement(charges: [], cleanupConfirmed: true)),
            .completed(text: "Hello", finishReason: "stop", usage: nil),
        ])
        try await fixture.waitForChildLifetimeRelease()
        XCTAssertGreaterThan(
            try fixture.postReadyBytes().count,
            NativeRuntimeProtocolV3.maximumGeneralRequestFrameBytes
        )
    }

    func testManualAndAdvertisedExpandedWorkspaceRequestsFailPreflightBeforeLaunchingChild() async throws {
        for provenance in [NativeModelContextCapacityProvenance.manual, .advertised] {
            let fixture = try NativeRuntimePythonFixture(mode: "success")
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let resolution = try NativeChatContextBudgetPolicy.resolve(
                NativeModelContextCapacity(limit: 131_072, provenance: provenance),
                purpose: .conversation
            )
            let workspace = try NativeWorkspaceConfiguration(
                grantID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                tools: ["listDirectory"]
            )
            let request = try NativeRuntimeGenerateRequest(
                requestID: "policy-\(provenance.rawValue)-workspace-preflight",
                prompt: String(repeating: "x", count: 80_000),
                provider: .developerDefault,
                maximumOutputTokens: resolution.maximumOutputTokens,
                contextPolicy: NativeRuntimeContextPolicy(resolution: resolution),
                workspace: workspace
            )

            do {
                for try await _ in supervisor.events(for: request, toolHandler: { _, _ in
                    XCTFail("A request rejected during preflight must not invoke workspace tools")
                    return .init(success: false, output: "Unexpected workspace tool call")
                }) {
                    XCTFail("An oversized \(provenance.rawValue) request emitted an event")
                }
                XCTFail("An oversized \(provenance.rawValue) request bypassed preflight")
            } catch {
                XCTAssertEqual(error as? NativeRuntimeError, .frameTooLarge, provenance.rawValue)
            }
            XCTAssertFalse(fixture.wasLaunched, provenance.rawValue)
        }
    }

    func testLegacyRequestRejectsAuthenticatedContextReceiptWithoutOptIn() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "context-policy-no-request-policy")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try request("no-policy")
        let prepared = try supervisor.prepareRun(for: request, toolHandler: nil,
            subscriptionBinding: nil, workspaceBinding: nil)
        var events: [NativeRuntimeEvent] = []
        do {
            for try await event in prepared.events() { events.append(event) }
            XCTFail("An authenticated peer cannot enable context accounting without the request policy")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse) }
        XCTAssertEqual(events, [.accepted])
        XCTAssertNil(prepared.contextAccountingSnapshot())
        try await fixture.waitForChildLifetimeRelease()
        try await waitForPreparedCleanup(prepared, .cancel, expected: .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testPreparedRunRetainsConfirmedContextReceiptBeforeResultThroughRouter() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "context-policy-confirmed-usage")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try contextPolicyRequest("context-confirmed")
        let router = NativeProviderRoutingRuntime(local: supervisor) { _, _ in
            XCTFail("Local context run must not resolve a subscription")
            return nil
        }
        let prepared = try router.prepareRun(for: request, toolHandler: nil,
                                                subscriptionBinding: nil, workspaceBinding: nil)

        var events: [NativeRuntimeEvent] = []
        for try await event in prepared.events() { events.append(event) }

        let progress = try NativeRuntimeContextProgress(phase: .ready, coveredCycles: 1, summaryRequests: 1)
        let reported = try NativeRuntimeTokenUsage(inputTokens: 11, outputTokens: 7, totalTokens: 18)
        let charge = try NativeRuntimeContextCharge(reservedInputTokens: 32_768,
                                                    reservedOutputTokens: 1_024, reported: reported)
        let settlement = try NativeRuntimeContextSettlement(charges: [charge], cleanupConfirmed: true)
        XCTAssertEqual(events, [
            .accepted,
            .contextProgress(try NativeRuntimeContextProgress(phase: .summarizing, coveredCycles: 1, summaryRequests: 1)),
            .contextProgress(progress),
            .contextSettled(settlement),
            .completed(text: "Hello", finishReason: "stop", usage: nil),
        ])

        guard let snapshot = prepared.contextAccountingSnapshot() else {
            return XCTFail("The prepared policy run lost its accounting receipt")
        }
        XCTAssertEqual(snapshot.requestID, request.requestID)
        XCTAssertEqual(snapshot.policy, request.contextPolicy)
        XCTAssertEqual(snapshot.progress, progress)
        XCTAssertEqual(snapshot.charges, [charge])
        XCTAssertEqual(snapshot.finalReceipt, .confirmed)
        XCTAssertTrue(snapshot.hasConfirmedSettlement)
        XCTAssertTrue(snapshot.isFrozen)

        try await fixture.waitForChildLifetimeRelease()
        try await waitForPreparedCleanup(prepared, .finish, expected: .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testPreparedRunKeepsAuthenticatedWitnessWhenItsStreamEventIsDroppedBeforeTerminal() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "witness-buffered")
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try criticalStateRequest("witness-buffered")
        let prepared = try supervisor.prepareRun(for: request, toolHandler: nil,
                                                subscriptionBinding: nil, workspaceBinding: nil)
        addTeardownBlock {
            prepared.requestCancellation()
            _ = await prepared.cleanup(.cancel)
            defer { fixture.remove() }
            try await fixture.waitForChildLifetimeRelease()
        }
        let stream = prepared.events()
        try await waitForFile(fixture.witnessFloodMarker)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while prepared.contextAccountingSnapshot()?.hasConfirmedSettlement != true {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeStarvationTestError.timedOut }
            try await Task.sleep(for: .milliseconds(2))
        }
        let witness = try NativeRuntimeRequestWitness(invocation: 1, receiptCount: 14)
        let beforeTerminal = try XCTUnwrap(prepared.contextAccountingSnapshot())
        XCTAssertEqual(beforeTerminal.expectedCriticalReceipts, 14)
        XCTAssertEqual(beforeTerminal.requestWitness, witness)
        XCTAssertTrue(beforeTerminal.hasConfirmedSettlement)
        XCTAssertFalse(beforeTerminal.isFrozen)

        try Data().write(to: fixture.witnessReleaseMarker, options: .atomic)
        var events: [NativeRuntimeEvent] = []
        for try await event in stream { events.append(event) }
        XCTAssertFalse(events.contains(.requestWitness(witness)), "the bounded stream must have dropped its old presentation event")
        XCTAssertEqual(events.last, .completed(text: String(repeating: "x", count: 150), finishReason: "stop", usage: nil))
        let final = try XCTUnwrap(prepared.contextAccountingSnapshot())
        XCTAssertEqual(final.requestWitness, witness)
        XCTAssertTrue(final.isFrozen)

        try await fixture.waitForChildLifetimeRelease()
        try await waitForPreparedCleanup(prepared, .finish, expected: .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testWitnessRefusesForeignReplayCountMismatchOutOfOrderAndAfterSettlement() async throws {
        let cases: [(String, NativeRuntimeError, Int?, NativeRuntimeContextFinalReceipt)] = [
            ("witness-foreign", .foreignResponse(expected: "witness-foreign", actual: "other-request"), nil, .unknown),
            ("witness-replay", .malformedResponse, 1, .unknown),
            ("witness-count-mismatch", .malformedResponse, nil, .unknown),
            ("witness-out-of-order", .malformedResponse, nil, .unknown),
            ("witness-after-settlement", .unexpectedEvent("request-witness"), nil, .confirmed),
        ]
        for (mode, expectedError, invocation, finalReceipt) in cases {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let request = try criticalStateRequest(mode)
            let prepared = try supervisor.prepareRun(for: request, toolHandler: nil,
                                                    subscriptionBinding: nil, workspaceBinding: nil)
            var events: [NativeRuntimeEvent] = []
            do {
                for try await event in prepared.events() { events.append(event) }
                XCTFail("Invalid witness was accepted: \(mode)")
            } catch { XCTAssertEqual(error as? NativeRuntimeError, expectedError, mode) }
            XCTAssertFalse(events.contains { if case .completed = $0 { return true }; return false }, mode)
            let snapshot = try XCTUnwrap(prepared.contextAccountingSnapshot())
            XCTAssertEqual(snapshot.expectedCriticalReceipts, 14, mode)
            XCTAssertEqual(snapshot.requestWitness?.invocation, invocation, mode)
            XCTAssertEqual(snapshot.finalReceipt, finalReceipt, mode)
            XCTAssertTrue(snapshot.isFrozen, mode)

            try await fixture.waitForChildLifetimeRelease()
            try await waitForPreparedCleanup(prepared, .cancel, expected: .settled)
            XCTAssertTrue(prepared.acknowledgeCleanup(), mode)
        }
    }

    func testWitnessCapabilityIsRequiredBeforeGenerateIsSent() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "witness-no-capability")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try criticalStateRequest("witness-no-capability")
        let prepared = try supervisor.prepareRun(for: request, toolHandler: nil,
                                                subscriptionBinding: nil, workspaceBinding: nil)
        do {
            for try await _ in prepared.events() { XCTFail("Unsupported witness runtime emitted an event") }
            XCTFail("Unsupported witness runtime accepted generation")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .runtimeFailure(
                code: "critical-state-witness-unsupported",
                message: "This runtime cannot verify critical tool states. Update the matching runtime before sending."))
        }
        try await fixture.waitForChildLifetimeRelease()
        XCTAssertTrue(try fixture.postReadyBytes().isEmpty)
        XCTAssertNil(prepared.contextAccountingSnapshot()?.requestWitness)
        try await waitForPreparedCleanup(prepared, .cancel, expected: .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testPreparedRunChildExitAfterConfirmedContextSettlementRetainsOnlyFixedLifecycleEvidence() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "context-policy-settled-child-exit")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try contextPolicyRequest("context-settled-child-exit")
        let prepared = try supervisor.prepareRun(for: request, toolHandler: nil,
                                                subscriptionBinding: nil, workspaceBinding: nil)
        var events: [NativeRuntimeEvent] = []

        do {
            for try await event in prepared.events() { events.append(event) }
            XCTFail("A child exit after settlement looked successful")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .childExited(1))
        }

        let settlement = try NativeRuntimeContextSettlement(charges: [], cleanupConfirmed: true)
        XCTAssertEqual(events, [.accepted, .contextSettled(settlement)])
        guard let snapshot = prepared.contextAccountingSnapshot() else {
            return XCTFail("The settled receipt was lost when the child exited")
        }
        XCTAssertEqual(snapshot.finalReceipt, .confirmed)
        XCTAssertTrue(snapshot.hasConfirmedSettlement)
        XCTAssertTrue(snapshot.isFrozen)

        try await fixture.waitForChildLifetimeRelease()
        try await waitForPreparedCleanup(prepared, .cancel, expected: .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testPreparedRunMissingContextReceiptRefusesResultAndMarksUsageUnknownThroughRouter() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "context-policy-missing-receipt")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try contextPolicyRequest("context-missing-receipt")
        let router = NativeProviderRoutingRuntime(local: supervisor) { _, _ in
            XCTFail("Local context run must not resolve a subscription")
            return nil
        }
        let prepared = try router.prepareRun(for: request, toolHandler: nil,
                                                subscriptionBinding: nil, workspaceBinding: nil)
        var events: [NativeRuntimeEvent] = []

        do {
            for try await event in prepared.events() { events.append(event) }
            XCTFail("A policy result without a settlement receipt looked successful")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .runtimeFailure(
                code: "context-settlement-missing",
                message: "The runtime did not confirm context accounting. This run has been stopped."
            ))
        }
        XCTAssertEqual(events, [.accepted, .delta("Hello")])
        guard let snapshot = prepared.contextAccountingSnapshot() else {
            return XCTFail("The prepared policy run lost its unknown settlement state")
        }
        XCTAssertNil(snapshot.progress)
        XCTAssertEqual(snapshot.charges, [])
        XCTAssertEqual(snapshot.finalReceipt, .unknown)
        XCTAssertTrue(snapshot.isFrozen)

        try await fixture.waitForChildLifetimeRelease()
        try await waitForPreparedCleanup(prepared, .cancel, expected: .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testPreparedRunCleanupFailureRetainsKnownUsageUntilPhysicalRetirementThroughRouter() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "context-policy-cleanup-unconfirmed")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try contextPolicyRequest("context-cleanup-unconfirmed")
        let router = NativeProviderRoutingRuntime(local: supervisor) { _, _ in
            XCTFail("Local context run must not resolve a subscription")
            return nil
        }
        let prepared = try router.prepareRun(for: request, toolHandler: nil,
                                                subscriptionBinding: nil, workspaceBinding: nil)
        var events: [NativeRuntimeEvent] = []

        do {
            for try await event in prepared.events() { events.append(event) }
            XCTFail("An unconfirmed context cleanup looked successful")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .runtimeFailure(
                code: "context-cleanup-incomplete",
                message: "Context processing could not confirm cleanup. This run has been stopped."
            ))
        }
        let progress = try NativeRuntimeContextProgress(phase: .summarizing, coveredCycles: 1, summaryRequests: 1)
        let reported = try NativeRuntimeTokenUsage(inputTokens: 11, outputTokens: 7, totalTokens: 18)
        let charge = try NativeRuntimeContextCharge(reservedInputTokens: 32_768,
                                                    reservedOutputTokens: 1_024, reported: reported)
        XCTAssertEqual(events, [.accepted, .contextProgress(progress)])
        guard let snapshot = prepared.contextAccountingSnapshot() else {
            return XCTFail("The prepared policy run lost its cleanup-failure receipt")
        }
        XCTAssertEqual(snapshot.progress, progress)
        XCTAssertEqual(snapshot.charges, [charge])
        XCTAssertEqual(snapshot.finalReceipt, .cleanupUnconfirmed)
        XCTAssertFalse(snapshot.hasConfirmedSettlement)
        XCTAssertTrue(snapshot.isFrozen)

        XCTAssertFalse(try fixture.childLifetimeReleased())
        try await fixture.waitForChildLifetimeRelease()
        try await waitForPreparedCleanup(prepared, .cancel, expected: .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testPreparedRunStopAfterProgressRetainsReservationWithoutLatePublicationThroughRouter() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "context-policy-progress-stop")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try contextPolicyRequest("context-progress-stop", timeout: .seconds(10))
        let router = NativeProviderRoutingRuntime(local: supervisor) { _, _ in
            XCTFail("Local context run must not resolve a subscription")
            return nil
        }
        let prepared = try router.prepareRun(for: request, toolHandler: nil,
                                                subscriptionBinding: nil, workspaceBinding: nil)
        let progressSeen = expectation(description: "authenticated context progress arrived")
        let events = NativeRuntimeEventProbe()
        let consumer = Task {
            do {
                for try await event in prepared.events() {
                    events.append(event)
                    if case .contextProgress = event { progressSeen.fulfill() }
                }
            } catch {
                if error is CancellationError { events.setError(.cancelled) }
                else if let error = error as? NativeRuntimeError { events.setError(error) }
                else { XCTFail("Unexpected router cancellation error: \(error)") }
            }
        }

        await fulfillment(of: [progressSeen], timeout: 3)
        prepared.requestCancellation()
        await consumer.value
        XCTAssertEqual(events.error, .cancelled)
        XCTAssertEqual(events.events, [
            .accepted,
            .contextProgress(try NativeRuntimeContextProgress(phase: .summarizing, coveredCycles: 1, summaryRequests: 1)),
        ])
        XCTAssertFalse(events.events.contains { event in
            if case .completed = event { return true }
            if case .contextSettled = event { return true }
            return false
        })
        guard let snapshot = prepared.contextAccountingSnapshot() else {
            return XCTFail("Stop discarded the prepared policy accounting")
        }
        XCTAssertEqual(snapshot.progress,
                       try NativeRuntimeContextProgress(phase: .summarizing, coveredCycles: 1, summaryRequests: 1))
        XCTAssertEqual(snapshot.charges, [try NativeRuntimeContextCharge(
            reservedInputTokens: 32_768, reservedOutputTokens: 1_024
        )])
        XCTAssertEqual(snapshot.finalReceipt, .unknown)
        XCTAssertTrue(snapshot.isFrozen)

        XCTAssertFalse(try fixture.childLifetimeReleased())
        try await fixture.waitForChildLifetimeRelease()
        try await waitForPreparedCleanup(prepared, .cancel, expected: .settled)
        XCTAssertTrue(prepared.acknowledgeCleanup())
    }

    func testForeignOrUnnegotiatedContextReceiptCannotModifyPreparedLedger() async throws {
        for (mode, expectedError) in [
            ("context-policy-foreign-receipt", NativeRuntimeError.foreignResponse(
                expected: "context-policy-foreign-receipt", actual: "other-request")),
            ("context-policy-unnegotiated-receipt", NativeRuntimeError.unexpectedEvent("context-settled")),
        ] {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let request = try contextPolicyRequest(mode)
            let prepared = try supervisor.prepareRun(for: request, toolHandler: nil,
                                                    subscriptionBinding: nil, workspaceBinding: nil)

            do {
                for try await _ in prepared.events() {}
                XCTFail("A non-negotiated context receipt was accepted: \(mode)")
            } catch { XCTAssertEqual(error as? NativeRuntimeError, expectedError, mode) }
            guard let snapshot = prepared.contextAccountingSnapshot() else {
                return XCTFail("The prepared policy run lost its rejected receipt state")
            }
            XCTAssertNil(snapshot.progress, mode)
            XCTAssertEqual(snapshot.charges, [], mode)
            XCTAssertEqual(snapshot.finalReceipt, .unknown, mode)
            XCTAssertTrue(snapshot.isFrozen, mode)

            try await fixture.waitForChildLifetimeRelease()
            try await waitForPreparedCleanup(prepared, .cancel, expected: .settled)
            XCTAssertTrue(prepared.acknowledgeCleanup(), mode)
        }
    }

    func testDuplicateOrPostReceiptPublicationIsRefusedWithoutChangingPreparedLedger() async throws {
        for (mode, rejectedType) in [
            ("context-policy-duplicate-receipt", "context-settled"),
            ("context-policy-postreceipt-delta", "delta"),
            ("context-policy-postreceipt-tool", "tool-call"),
        ] {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let request = try contextPolicyRequest(mode)
            let prepared = try supervisor.prepareRun(for: request, toolHandler: nil,
                                                    subscriptionBinding: nil, workspaceBinding: nil)
            var events: [NativeRuntimeEvent] = []

            do {
                for try await event in prepared.events() { events.append(event) }
                XCTFail("Publication after a confirmed receipt was accepted: \(mode)")
            } catch {
                XCTAssertEqual(error as? NativeRuntimeError, .unexpectedEvent(rejectedType), mode)
            }
            XCTAssertEqual(events, [
                .accepted,
                .contextSettled(try NativeRuntimeContextSettlement(charges: [], cleanupConfirmed: true)),
            ], mode)
            guard let snapshot = prepared.contextAccountingSnapshot() else {
                return XCTFail("The prepared policy run lost its confirmed receipt")
            }
            XCTAssertNil(snapshot.progress, mode)
            XCTAssertEqual(snapshot.charges, [], mode)
            XCTAssertEqual(snapshot.finalReceipt, .confirmed, mode)
            XCTAssertTrue(snapshot.isFrozen, mode)

            try await fixture.waitForChildLifetimeRelease()
            try await waitForPreparedCleanup(prepared, .cancel, expected: .settled)
            XCTAssertTrue(prepared.acknowledgeCleanup(), mode)
        }
    }

    func testNonCloexecParentDescriptorIsNotInheritedByAuthenticatedChild() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "success")
        defer { fixture.remove() }
        let descriptorPath = fixture.directory.appendingPathComponent("parent-only")
        let descriptor = Darwin.open(descriptorPath.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        guard descriptor >= 0 else { return }
        defer { Darwin.close(descriptor) }
        XCTAssertEqual(Darwin.fcntl(descriptor, F_SETFD, 0), 0)

        let supervisor = NativeRuntimeProcessSupervisor(
            locator: fixture.locator(probingInaccessibleDescriptor: descriptor)
        )
        var events: [NativeRuntimeEvent] = []
        for try await event in supervisor.events(for: try request("descriptor-isolation")) {
            events.append(event)
        }
        let usage = try NativeRuntimeTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 19)
        XCTAssertEqual(events.last, .completed(text: "Hello", finishReason: "stop", usage: usage))
    }

    func testRapidCancellationAndReapingStressCompletesWithoutLifecycleFailure() async throws {
        for index in 0..<12 {
            let fixture = try NativeRuntimePythonFixture(mode: "timeout")
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let request = try request("stress_\(index)", timeout: .seconds(5))
            let reader = Task { () -> NativeRuntimeError? in
                do { for try await _ in supervisor.events(for: request) {}; return nil }
                catch { return error as? NativeRuntimeError }
            }
            for _ in 0..<100 {
                if fixture.wasLaunched { break }
                try await Task.sleep(for: .milliseconds(2))
            }
            XCTAssertTrue(fixture.wasLaunched)
            await supervisor.cancel(requestID: request.requestID)
            let cancellation = await reader.value
            XCTAssertEqual(cancellation, .cancelled)
            fixture.remove()
        }
    }

    func testCancellationBeforeStreamAdmissionNeverLaunchesChild() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "success")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try request("prelaunch-cancel")

        await supervisor.cancel(requestID: request.requestID)
        do {
            for try await _ in supervisor.events(for: request) {}
            XCTFail("Pre-cancelled request looked successful")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(fixture.wasLaunched)
    }

    func testRealChildProcessStreamsAcceptedDeltasAndTerminalResult() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "success")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try request("success")
        var events: [NativeRuntimeEvent] = []
        for try await event in supervisor.events(for: request) { events.append(event) }
        let usage = try NativeRuntimeTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 19)
        XCTAssertEqual(events, [
            .accepted, .delta("Hel"), .delta("lo"),
            .completed(text: "Hello", finishReason: "stop", usage: usage),
        ])
    }

    func testAuthenticatedResultDistinguishesZeroUsageFromMissingUsage() async throws {
        for (mode, expectedUsage) in [
            ("zero-usage", try NativeRuntimeTokenUsage(inputTokens: 0, outputTokens: 0, totalTokens: 0)),
            ("missing-usage", nil),
        ] {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            var events: [NativeRuntimeEvent] = []
            for try await event in supervisor.events(for: try request(mode)) { events.append(event) }
            XCTAssertEqual(
                events.last,
                .completed(text: "Hello", finishReason: "stop", usage: expectedUsage),
                mode
            )
        }
    }

    func testAuthenticatedMalformedUsageFailsClosed() async throws {
        for mode in ["usage-null", "usage-empty", "usage-unknown", "usage-negative",
                     "usage-fractional", "usage-overflow"] {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            do {
                for try await _ in supervisor.events(for: try request(mode)) {}
                XCTFail("Authenticated malformed usage was accepted: \(mode)")
            } catch {
                XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse, mode)
            }
        }
    }

    func testAuthenticatedHTTPFailureMetadataPreservesFixedUserMessage() async throws {
        for (mode, expectedMessage) in [
            ("provider-http-rate-limit", "The model server is busy or rate limited. Wait briefly and try again. (HTTP 429, provider code rate_limit_exceeded)."),
            ("provider-http-status-only", "The model server returned a server error. Check the server and try again. (HTTP 503)."),
            ("provider-http-code-only", "The model server is busy or rate limited. Wait briefly and try again. (provider code rate_limit_exceeded)."),
            ("provider-http-decimal-code", "The model server is busy or rate limited. Wait briefly and try again. (HTTP 429, provider code 429)."),
        ] {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            do {
                for try await _ in supervisor.events(for: try request(mode)) {}
                XCTFail("Authenticated provider failure was accepted: \(mode)")
            } catch {
                XCTAssertEqual(error.localizedDescription, expectedMessage, mode)
                XCTAssertFalse(error.localizedDescription.contains("private upstream detail"), mode)
            }
        }
    }

    func testAuthenticatedMalformedHTTPFailureMetadataFailsClosed() async throws {
        for mode in ["provider-http-wrong-type", "provider-http-invalid-status",
                     "provider-http-invalid-code", "provider-http-unmatched-decimal"] {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            do {
                for try await _ in supervisor.events(for: try request(mode)) {}
                XCTFail("Malformed authenticated provider failure was accepted: \(mode)")
            } catch {
                XCTAssertEqual(error as? NativeRuntimeError, .malformedResponse, mode)
            }
        }
    }

    func testWrongRequestIDIsRejectedAndChildIsRetired() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "wrong-id")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let expected = try request("owned-request")
        do {
            for try await _ in supervisor.events(for: expected) {}
            XCTFail("Foreign response was accepted")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError,
                           .foreignResponse(expected: "owned-request", actual: "foreign-request"))
        }
    }

    func testUnsafeCapabilitiesAreRejectedBeforePromptIsSent() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "unsafe")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try request("unsafe")) {}
            XCTFail("Unsafe runtime was accepted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities) }
    }

    func testMissingAuthenticationChallengeIsRejected() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "missing-auth")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try request("missing-auth")) {}
            XCTFail("Unauthenticated runtime was accepted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .authenticationFailed) }
    }

    func testInvalidAuthenticationChallengeIsRejected() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "invalid-auth")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try request("invalid-auth")) {}
            XCTFail("Invalid challenge was accepted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .authenticationFailed) }
    }

    func testRepeatedChallengeIsRejected() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "replay-challenge")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try request("replay-challenge")) {}
            XCTFail("Repeated challenge was accepted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .replayedHandshake) }
    }

    func testReplayedAuthenticatedResponseIsRejected() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "replay-response")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try request("replay-response")) {}
            XCTFail("Replayed response was accepted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .replayedResponse(1)) }
    }

    func testGappedAuthenticatedResponseIsRejected() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "gap-response")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try request("gap-response")) {}
            XCTFail("Gapped response was accepted")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .invalidResponseSequence(expected: 1, actual: 2))
        }
    }

    func testInvalidAuthenticatedResponseMACIsRejected() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "bad-mac")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try request("bad-mac")) {}
            XCTFail("Invalid response MAC was accepted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .authenticationFailed) }
    }

    func testForeignAuthenticatedSessionIsRejected() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "foreign-session")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try request("foreign-session")) {}
            XCTFail("Foreign session was accepted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .foreignSession) }
    }

    func testForeignAuthenticatedReadyIdentityIsRejected() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "foreign-ready")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try request("foreign-ready")) {}
            XCTFail("Foreign authenticated readiness was accepted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .authenticationFailed) }
    }

    func testOversizedOutputFrameFailsWithoutWaitingForChildExit() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "oversize")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try request("oversize")) {}
            XCTFail("Oversized frame was accepted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .frameTooLarge) }
    }

    func testChildCrashIsVisible() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "crash")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        do {
            for try await _ in supervisor.events(for: try request("crash")) {}
            XCTFail("Child crash looked successful")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .childExited(9)) }
    }

    func testTimeoutTerminatesBlockedChild() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "timeout")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let started = ContinuousClock.now
        do {
            for try await _ in supervisor.events(for: try request("timeout", timeout: .seconds(1))) {}
            XCTFail("Blocked child looked successful")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .timedOut) }
        XCTAssertLessThan(started.duration(to: .now), .seconds(3))
    }

    func testExplicitCancellationIsIdempotentAndEndsStream() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "timeout")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        let request = try self.request("cancel", timeout: .seconds(10))
        let reader = Task { () -> NativeRuntimeError? in
            do { for try await _ in supervisor.events(for: request) {}; return nil }
            catch { return error as? NativeRuntimeError }
        }
        try await Task.sleep(for: .milliseconds(100))
        await supervisor.cancel(requestID: request.requestID)
        await supervisor.cancel(requestID: request.requestID)
        let cancellation = await reader.value
        XCTAssertEqual(cancellation, .cancelled)
    }

    func testMissingExecutableFailsWithoutLaunchingShell() async throws {
        let missing = URL(fileURLWithPath: "/private/tmp/fusion-does-not-exist")
        let supervisor = NativeRuntimeProcessSupervisor(locator: StaticNativeRuntimeExecutableLocator(
            location: .init(executableURL: missing)
        ))
        do {
            for try await _ in supervisor.events(for: try request("missing")) {}
            XCTFail("Missing executable looked successful")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .runtimeUnavailable) }
    }

    func testOrdinaryContextEscapedOutputFitsAuthenticatedEnvelope() async throws {
        let fixture = try NativeRuntimePythonFixture(mode: "context-wide-output")
        defer { fixture.remove() }
        let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
        var result: String?
        for try await event in supervisor.events(for: try contextPolicyRequest("wide-output")) {
            if case .completed(let text, _, _) = event { result = text }
        }
        XCTAssertEqual(result?.utf8.count, 262_144)
        XCTAssertEqual(result, String(repeating: "\u{1}", count: 262_144))
    }

    func testOrdinaryContextIdleResetsOnAnswerReasoningAndToolArgumentProgress() async throws {
        for mode in ["idle-answer", "idle-reasoning", "idle-tool-progress"] {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            var completed = false
            for try await event in supervisor.events(for: try contextPolicyRequest(mode, timeout: .seconds(1))) {
                if case .completed(let text, _, _) = event { XCTAssertEqual(text, "Answer"); completed = true }
            }
            XCTAssertTrue(completed, mode)
        }
    }

    func testIdleStreamStallsAfterRealProgressAndLegacyKeepsTotalDeadline() async throws {
        for mode in ["idle-stall", "idle-legacy"] {
            let fixture = try NativeRuntimePythonFixture(mode: mode)
            defer { fixture.remove() }
            let supervisor = NativeRuntimeProcessSupervisor(locator: fixture.locator)
            let input = try mode == "idle-legacy" ? request(mode, timeout: .seconds(1)) : contextPolicyRequest(mode, timeout: .seconds(1))
            do {
                for try await _ in supervisor.events(for: input) {}
                XCTFail("Must enforce bounded idle or legacy total timeout")
            } catch { XCTAssertEqual(error as? NativeRuntimeError, .timedOut) }
        }
    }

    private func request(_ id: String, timeout: Duration = .seconds(5)) throws -> NativeRuntimeGenerateRequest {
        try NativeRuntimeGenerateRequest(requestID: id, prompt: "hello", provider: .developerDefault,
                                         timeout: timeout)
    }

    private func contextPolicyRequest(
        _ id: String,
        timeout: Duration = .seconds(5)
    ) throws -> NativeRuntimeGenerateRequest {
        let policy = try NativeRuntimeContextPolicy(resolution: NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .fallback), purpose: .summary
        ))
        return try NativeRuntimeGenerateRequest(
            requestID: id,
            prompt: "continue",
            provider: .developerDefault,
            timeout: timeout,
            maximumOutputTokens: policy.outputReserveTokens,
            contextPolicy: policy
        )
    }

    private func criticalStateRequest(_ id: String) throws -> NativeRuntimeGenerateRequest {
        let policy = try XCTUnwrap(contextPolicyRequest(id).contextPolicy)
        return try NativeRuntimeGenerateRequest(
            requestID: id, prompt: "continue",
            history: [.init(role: .assistant, content: "Trusted critical state fixture")],
            provider: .developerDefault, maximumOutputTokens: policy.outputReserveTokens,
            contextPolicy: policy,
            criticalStateExpectation: .init(version: 1, historyIndex: 0, receiptCount: 14))
    }

    private func starvationWorkspaceRequest() throws -> (NativeRuntimeGenerateRequest, Data) {
        let provider = NativeLocalModelProvider.developerDefault
        let proof = try NativeModelContextLiveProof(
            kind: provider.kind,
            baseURL: provider.baseUrl,
            modelID: provider.modelId,
            serverObservedInputTokens: 122_880,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let capacity = NativeModelContextCapacity(
            limit: 131_072,
            provenance: .manual
        ).applying(
            liveProof: proof,
            kind: provider.kind,
            baseURL: provider.baseUrl,
            modelID: provider.modelId
        )
        let resolution = try NativeChatContextBudgetPolicy.resolve(
            capacity,
            purpose: .conversation,
            providerMaximumOutputTokens: 8_192
        )
        let history = [
            NativeChatHistoryMessage(role: .user, content: String(repeating: "\u{1}", count: 32_768)),
            NativeChatHistoryMessage(role: .assistant, content: String(repeating: "\u{1}", count: 32_767)),
        ]
        let workspace = try NativeWorkspaceConfiguration(
            grantID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            tools: ["listDirectory"]
        )
        let request = try NativeRuntimeGenerateRequest(
            requestID: "authenticated-write-starvation",
            prompt: "x",
            history: history,
            provider: provider,
            timeout: .seconds(10),
            maximumOutputTokens: resolution.maximumOutputTokens,
            contextPolicy: NativeRuntimeContextPolicy(resolution: resolution),
            expandedFrameAuthorization: try NativeRuntimeExpandedFrameAuthorization.liveProven(
                resolution: resolution,
                provider: provider
            ),
            workspace: workspace
        )
        let session = NativeRuntimeWireCodec.base64URL(Data(repeating: 0, count: 32))
        let frame = try NativeRuntimeWireCodec.authenticatedRequest(
            payload: NativeRuntimeWireCodec.generate(request),
            sessionKey: Data(repeating: 0, count: 32),
            sessionID: session,
            sequence: NativeRuntimeProtocolV3.maximumSafeSequence
        )
        return (request, frame)
    }

    private func waitForFile(_ url: URL) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !FileManager.default.fileExists(atPath: url.path) {
            guard ContinuousClock.now < deadline else {
                XCTFail("The authenticated child never published its causal starvation marker")
                throw NativeRuntimeStarvationTestError.timedOut
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func boundedPreparedCleanup(
        _ prepared: NativePreparedRuntimeRun,
        _ mode: NativeRuntimeCleanupMode
    ) async throws -> NativeRuntimeCleanupState {
        let completed = expectation(description: "bounded prepared cleanup snapshot returned")
        let observation = NativeRuntimeCleanupStateProbe()
        Task.detached {
            observation.set(await prepared.cleanup(mode))
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 2)
        guard let state = observation.value else {
            throw NativeRuntimeStarvationTestError.timedOut
        }
        return state
    }

    private func waitForPreparedCleanup(
        _ prepared: NativePreparedRuntimeRun,
        _ mode: NativeRuntimeCleanupMode,
        expected: NativeRuntimeCleanupState
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            if try await boundedPreparedCleanup(prepared, mode) == expected { return }
            guard ContinuousClock.now < deadline else { throw NativeRuntimeStarvationTestError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private struct NativeRuntimePythonFixture {
    let directory: URL
    let script: URL
    let marker: URL
    let mode: String

    init(mode: String) throws {
        self.mode = mode
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-runtime-tests-\(UUID().uuidString)")
        script = directory.appendingPathComponent("fixture.py")
        marker = directory.appendingPathComponent("launched")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(Self.source.utf8).write(to: script, options: .atomic)
    }

    var locator: StaticNativeRuntimeExecutableLocator {
        StaticNativeRuntimeExecutableLocator(location: location)
    }

    var location: NativeRuntimeExecutableLocation {
        .init(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [script.path, mode, marker.path]
        )
    }

    var starvationMarker: URL { URL(fileURLWithPath: marker.path + ".starved") }
    var lifetimeMarker: URL { URL(fileURLWithPath: marker.path + ".lifetime") }
    var generateMarker: URL { URL(fileURLWithPath: marker.path + ".generate") }
    var postReadyEOFMarker: URL { URL(fileURLWithPath: marker.path + ".eof") }
    var witnessFloodMarker: URL { URL(fileURLWithPath: marker.path + ".flood") }
    var witnessReleaseMarker: URL { URL(fileURLWithPath: marker.path + ".release") }

    func locator(probingInaccessibleDescriptor descriptor: Int32) -> StaticNativeRuntimeExecutableLocator {
        StaticNativeRuntimeExecutableLocator(location: .init(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [script.path, mode, marker.path, String(descriptor)]
        ))
    }

    var wasLaunched: Bool { FileManager.default.fileExists(atPath: marker.path) }
    var observedPostReadyEOF: Bool { FileManager.default.fileExists(atPath: postReadyEOFMarker.path) }
    func postReadyBytes() throws -> Data { try Data(contentsOf: generateMarker) }

    func childLifetimeReleased() throws -> Bool {
        let descriptor = Darwin.open(lifetimeMarker.path, O_RDWR)
        guard descriptor >= 0 else {
            if errno == ENOENT { return false }
            throw NativeRuntimeStarvationTestError.lifetimeObservationFailed(errno)
        }
        defer { Darwin.close(descriptor) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(descriptor, LOCK_UN)
            return true
        }
        if errno == EWOULDBLOCK { return false }
        throw NativeRuntimeStarvationTestError.lifetimeObservationFailed(errno)
    }

    func waitForChildLifetimeRelease() async throws {
        guard wasLaunched else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !(try childLifetimeReleased()) {
            guard ContinuousClock.now < deadline else {
                throw NativeRuntimeStarvationTestError.lifetimeReleaseTimedOut
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    private static let source = #"""
import base64, fcntl, hashlib, hmac, json, os, select, signal, sys, time

mode = sys.argv[1]
context_policy_modes = (
    "context-wide-output",
    "idle-answer", "idle-reasoning", "idle-tool-progress", "idle-stall",
    "context-policy-unsupported",
    "context-policy-success",
    "context-policy-expanded-success",
    "context-policy-no-request-policy",
    "context-policy-confirmed-usage",
    "context-policy-missing-receipt",
    "context-policy-cleanup-unconfirmed",
    "context-policy-settled-child-exit",
    "context-policy-progress-stop",
    "context-policy-foreign-receipt",
    "context-policy-unnegotiated-receipt",
    "context-policy-duplicate-receipt",
    "context-policy-postreceipt-delta",
    "context-policy-postreceipt-tool",
)
turn_budget_modes = ("turn-budget-supported", "turn-budget-legacy", "turn-budget-wrong-version", "turn-budget-extra-key")
witness_modes = ("witness-buffered", "witness-foreign", "witness-replay", "witness-count-mismatch",
                 "witness-out-of-order", "witness-after-settlement", "witness-no-capability")
if mode in ("stdin-starvation", "immediate-exit-success"):
    signal.alarm(8)
with open(sys.argv[2], "xb"):
    pass
reasoning_modes = ("reasoning-success", "reasoning-overflow")
reply_modes = ("reply-with-tool", "reply-without-tool", "reply-with-tool-after-newline")
if mode in ("stdin-starvation", "immediate-exit-success", "success-with-lifetime", "invalid-tool-calls") or mode in context_policy_modes + turn_budget_modes + witness_modes + reasoning_modes + reply_modes:
    lifetime = open(sys.argv[2] + ".lifetime", "x+")
    fcntl.flock(lifetime.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
if len(sys.argv) > 3:
    try:
        os.fstat(int(sys.argv[3]))
    except OSError:
        pass
    else:
        os._exit(12)
PROTOCOL = "fusion.native-runtime"
VERSION = 3
SECRET_ENV = "FUSION_NATIVE_RUNTIME_BOOTSTRAP_SECRET"

def emit(value):
    sys.stdout.write(json.dumps(value, separators=(",", ":")) + "\n")
    sys.stdout.flush()

def b64(value):
    return base64.urlsafe_b64encode(value).decode("ascii").rstrip("=")

def unb64(value):
    return base64.urlsafe_b64decode(value + "=" * ((4 - len(value) % 4) % 4))

def digest(key, value):
    return hmac.new(key, value.encode("utf-8"), hashlib.sha256).digest()

def base(kind):
    return {"protocol":PROTOCOL,"version":VERSION,"type":kind}

def response(payload, sequence, session_id, session_key):
    encoded = b64(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    mac_input = f"{PROTOCOL}|{VERSION}|response|{session_id}|{sequence}|{encoded}"
    return {**base("response"), "sessionId":session_id, "sequence":sequence,
            "payload":encoded, "mac":b64(digest(session_key, mac_input))}

if mode == "crash":
    os._exit(9)

secret_text = os.environ.pop(SECRET_ENV, None)
if secret_text is None:
    os._exit(8)
secret = unb64(secret_text)

if mode == "missing-auth":
    emit({**base("ready"), "capabilities":{"generate":True,"cancel":True,"tools":False,"filesystem":False}})
    time.sleep(5)
    sys.exit(0)

if mode == "invalid-auth":
    emit({**base("challenge"), "algorithm":"HMAC-SHA256", "childNonce":"invalid"})
    time.sleep(5)
    sys.exit(0)

child_nonce = b64(bytes(range(32)))
challenge = {**base("challenge"), "algorithm":"HMAC-SHA256", "childNonce":child_nonce}
emit(challenge)
if mode == "replay-challenge":
    emit(challenge)
    time.sleep(5)
    sys.exit(0)

auth_line = sys.stdin.readline()
if not auth_line:
    sys.exit(2)
auth = json.loads(auth_line)
client_nonce = auth["clientNonce"]
proof_input = f"{PROTOCOL}|{VERSION}|client-auth|{auth['requestId']}|{child_nonce}|{client_nonce}"
if auth.get("protocol") != PROTOCOL or auth.get("version") != VERSION or auth.get("type") != "authenticate":
    sys.exit(3)
if not hmac.compare_digest(auth["proof"], b64(digest(secret, proof_input))):
    sys.exit(4)

salt = f"{child_nonce}|{client_nonce}".encode("utf-8")
info = f"{PROTOCOL}|{VERSION}|session-key".encode("utf-8")
prk = hmac.new(salt, secret, hashlib.sha256).digest()
session_key = hmac.new(prk, info + b"\x01", hashlib.sha256).digest()
session_id = b64(digest(session_key, f"{PROTOCOL}|{VERSION}|session-id"))
ready_payload = {
    "type":"ready", "requestId":auth["requestId"], "sessionId":session_id,
    "capabilities":{"generate":True,"cancel":True,"tools":True,"filesystem":mode == "unsafe",
                    "toolNames":["proposeNativeFile"],"fileProposals":{"version":1,"modes":["create","replace"],"maximumTextUTF8Bytes":16384,"maximumProposalsPerTurn":1},
                    "workspaceTools":{"version":6,"maximumFileUTF8Bytes":262144,"maximumFragmentUTF8Bytes":16384,"maximumReadContextUTF8BytesPerTurn":1048576,"maximumResultUTF8BytesPerTurn":8388608,"maximumFrameBytes":4194304,"approvalToolNames":["createFile","replaceFile","editFile","createDirectory","movePath","trashPath","runCommand"],"toolNames":["listDirectory","readFile","readFileRange","searchFiles","createFile","replaceFile","editFile","createDirectory","movePath","trashPath","runCommand"],"maximumResultUTF8Bytes":2097152,"maximumCallsPerTurn":96,"maximumApprovalWaitMs":600000,"maximumExecutionWaitMs":605000}},
    "limits":{"maxFrameBytes":65536}
}
if (mode in context_policy_modes + witness_modes or mode == "stdin-starvation") and mode != "context-policy-unsupported":
    ready_payload["limits"]["contextPolicy"] = {
        "version":1,
        "accountingPolicy":"estimated-openai-compatible-body-v1"
    }
if mode in witness_modes and mode != "witness-no-capability":
    ready_payload["limits"]["criticalStateWitness"] = {"version":1}
if mode in ("turn-budget-supported", "turn-budget-wrong-version", "turn-budget-extra-key"):
    ready_payload["limits"]["turnOutputBudget"] = {
        "version":1 if mode == "turn-budget-supported" else 2,
        "minimumTokens":64,
        "maximumTokens":65536
    }
    if mode == "turn-budget-extra-key":
        ready_payload["limits"]["turnOutputBudget"]["ambientOverride"] = True
if mode == "unknown-tool":
    ready_payload["capabilities"]["toolNames"].append("terminal")
if mode == "extra-capability":
    ready_payload["capabilities"]["ambientWorkspace"] = True
if mode == "foreign-ready":
    ready_payload["requestId"] = "foreign-authentication"
ready_sequence = 2 if mode == "gap-response" else 1
ready = response(ready_payload, ready_sequence, session_id, session_key)
if mode == "bad-mac":
    ready["mac"] = "A" * 43
if mode == "foreign-session":
    ready["sessionId"] = "A" * 43
if mode in context_policy_modes + turn_budget_modes + witness_modes:
    signal.signal(signal.SIGTERM, lambda _signum, _frame: None)
emit(ready)
if mode in ("unsafe", "unknown-tool", "extra-capability", "gap-response", "bad-mac", "foreign-session", "foreign-ready"):
    time.sleep(5)
    sys.exit(0)
if mode == "replay-response":
    emit(ready)
    time.sleep(5)
    sys.exit(0)

if mode == "stdin-starvation":
    prefix = os.read(sys.stdin.fileno(), 1024)
    starvation_path = sys.argv[2] + ".starved"
    with open(starvation_path + ".tmp", "x") as receipt:
        receipt.write(str(len(prefix)))
        receipt.flush()
        os.fsync(receipt.fileno())
    os.replace(starvation_path + ".tmp", starvation_path)
    while True:
        signal.pause()

if mode in context_policy_modes + turn_budget_modes + witness_modes:
    input_descriptor = sys.stdin.fileno()
    os.set_blocking(input_descriptor, False)
    post_ready_bytes = bytearray()
    post_ready_eof = False
    read_deadline = time.monotonic() + 0.20
    while time.monotonic() < read_deadline:
        readable, _, _ = select.select([input_descriptor], [], [], 0.01)
        if not readable:
            continue
        try:
            chunk = os.read(input_descriptor, 65536)
        except BlockingIOError:
            continue
        if not chunk:
            post_ready_eof = True
            break
        post_ready_bytes.extend(chunk)
        if b"\n" in post_ready_bytes:
            break
    with open(sys.argv[2] + ".generate", "xb") as receipt:
        receipt.write(post_ready_bytes)
    if post_ready_eof:
        with open(sys.argv[2] + ".eof", "xb"):
            pass
    if not post_ready_bytes:
        sys.exit(5 if post_ready_eof else 15)
    newline = post_ready_bytes.find(b"\n")
    if newline < 0:
        sys.exit(16)
    line = bytes(post_ready_bytes[:newline]).decode("utf-8")
else:
    line = sys.stdin.readline()
    if not line:
        sys.exit(5)
    with open(sys.argv[2] + ".generate", "xb"):
        pass
outer = json.loads(line)
if outer.get("protocol") != PROTOCOL or outer.get("version") != VERSION or outer.get("type") != "request":
    sys.exit(6)
if outer.get("sessionId") != session_id or outer.get("sequence") != 1:
    sys.exit(7)
request_mac_input = f"{PROTOCOL}|{VERSION}|request|{session_id}|1|{outer['payload']}"
if not hmac.compare_digest(outer["mac"], b64(digest(session_key, request_mac_input))):
    sys.exit(10)
request = json.loads(unb64(outer["payload"]).decode("utf-8"))
request_id = request["requestId"]
if mode == "turn-budget-supported" and request.get("maxTurnOutputTokens") != 32768:
    os._exit(14)
if mode == "turn-budget-legacy" and "maxTurnOutputTokens" in request:
    os._exit(14)
if mode == "context-policy-success":
    expected_policy = {
        "version":1,
        "capacityTokens":32768,
        "capacityProvenance":"fallback",
        "outputReserveTokens":2048,
        "accountingPolicy":"estimated-openai-compatible-body-v1"
    }
    if request.get("contextPolicy") != expected_policy or request.get("maxOutputTokens") != 2048:
        os._exit(14)
if mode == "context-policy-expanded-success":
    expected_policy = {
        "version":1,
        "capacityTokens":131072,
        "capacityProvenance":"manual",
        "outputReserveTokens":8192,
        "accountingPolicy":"estimated-openai-compatible-body-v1"
    }
    if request.get("contextPolicy") != expected_policy or request.get("maxOutputTokens") != 8192:
        os._exit(14)
if mode.startswith("context-policy-") and mode not in (
    "context-policy-unsupported", "context-policy-no-request-policy", "context-policy-expanded-success"
):
    expected_policy = {
        "version":1,
        "capacityTokens":32768,
        "capacityProvenance":"fallback",
        "outputReserveTokens":2048,
        "accountingPolicy":"estimated-openai-compatible-body-v1"
    }
    if request.get("contextPolicy") != expected_policy or request.get("maxOutputTokens") != 2048:
        os._exit(14)
if mode in witness_modes:
    expected_policy = {"version":1,"capacityTokens":32768,"capacityProvenance":"fallback",
                       "outputReserveTokens":2048,"accountingPolicy":"estimated-openai-compatible-body-v1"}
    if (request.get("contextPolicy") != expected_policy or request.get("maxOutputTokens") != 2048
            or request.get("criticalStateExpectation") != {"version":1,"historyIndex":0,"receiptCount":14}
            or request.get("history") != [{"role":"assistant","content":"Trusted critical state fixture"}]):
        os._exit(14)
if mode.startswith("proposal-"):
    context = request.get("fileAssistance", {"contextId":"12345678-1234-1234-1234-123456789abc","mode":"replace"})
    proposal = {"version":1,"contextId":context["contextId"],"mode":context["mode"],"text":"\ufeffafter\r\n"}
    if mode == "proposal-create":
        proposal["text"] = ""
        proposal["suggestedName"] = "new.swift"
    if mode == "proposal-foreign-context":
        proposal["contextId"] = "aaaaaaaa-1234-1234-1234-123456789abc"
    if mode == "proposal-wrong-mode":
        proposal["mode"] = "create"
        proposal["suggestedName"] = "new.swift"
    if mode == "proposal-extra-key":
        proposal["saved"] = True
    accepted = {"type":"accepted", "requestId":request_id}
    if mode == "proposal-early":
        accepted["proposal"] = proposal
    emit(response(accepted, 2, session_id, session_key))
    if mode == "proposal-cancel-delayed":
        time.sleep(1)
    if mode == "proposal-explanation-big":
        emit(response({"type":"delta","requestId":request_id,"text":"x"*16385},3,session_id,session_key))
        time.sleep(5)
        sys.exit(0)
    result = {"type":"result","requestId":request_id,"text":"","finishReason":"tool-calls","proposal":proposal}
    if mode == "proposal-null":
        result["proposal"] = None
    if mode == "proposal-length":
        result["finishReason"] = "length"
    emit(response(result,3,session_id,session_key))
    time.sleep(5)
    sys.exit(0)
if mode == "immediate-exit-success":
    text = "x" * 65536
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    emit(response({"type":"delta", "requestId":request_id, "text":text}, 3, session_id, session_key))
    emit(response({"type":"result", "requestId":request_id, "text":text, "finishReason":"stop"}, 4, session_id, session_key))
    sys.stdout.flush()
    os._exit(0)
elif mode == "wrong-id":
    emit(response({"type":"accepted", "requestId":"foreign-request"}, 2, session_id, session_key))
    time.sleep(5)
elif mode == "oversize":
    sys.stdout.write("x" * 300000 + "\n"); sys.stdout.flush(); time.sleep(5)
elif mode == "context-wide-output":
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    text = chr(1) * 262144
    emit(response({"type":"delta", "requestId":request_id, "text":text}, 3, session_id, session_key))
    emit(response({"type":"context-settled", "requestId":request_id, "charges":[], "cleanupConfirmed":True}, 4, session_id, session_key))
    emit(response({"type":"result", "requestId":request_id, "text":text, "finishReason":"stop"}, 5, session_id, session_key))
    time.sleep(5)
elif mode.startswith("idle-"):
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    sequence = 3
    for index in range(4):
        time.sleep(0.35)
        progress = {"type":"model-progress", "requestId":request_id} if mode == "idle-tool-progress" else {"type":"reasoning-delta" if mode in ("idle-reasoning", "idle-stall") else "delta", "requestId":request_id, "text":"Thought" if mode in ("idle-reasoning", "idle-stall") else "Answ"[index]}
        emit(response(progress, sequence, session_id, session_key)); sequence += 1
        if mode == "idle-stall":
            time.sleep(30)
    if mode not in ("idle-answer", "idle-legacy"):
        emit(response({"type":"delta", "requestId":request_id, "text":"Answer"}, sequence, session_id, session_key)); sequence += 1
    else:
        emit(response({"type":"delta", "requestId":request_id, "text":"er"}, sequence, session_id, session_key)); sequence += 1
    if mode != "idle-legacy":
        emit(response({"type":"context-settled", "requestId":request_id, "charges":[], "cleanupConfirmed":True}, sequence, session_id, session_key)); sequence += 1
    emit(response({"type":"result", "requestId":request_id, "text":"Answer", "finishReason":"stop"}, sequence, session_id, session_key))
    time.sleep(5)
elif mode == "timeout":
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    time.sleep(30)
elif mode.startswith("provider-http-"):
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    failure = {"type":"failure", "requestId":request_id,
               "code":"provider-unavailable" if mode == "provider-http-status-only" else "provider-rate-limited",
               "message":"private upstream detail"}
    metadata = {
        "provider-http-rate-limit": {"httpStatus":429, "providerCode":"rate_limit_exceeded"},
        "provider-http-status-only": {"httpStatus":503},
        "provider-http-code-only": {"providerCode":"rate_limit_exceeded"},
        "provider-http-decimal-code": {"httpStatus":429, "providerCode":"429"},
        "provider-http-wrong-type": {"httpStatus":"429", "providerCode":"rate_limit_exceeded"},
        "provider-http-invalid-status": {"httpStatus":200, "providerCode":"rate_limit_exceeded"},
        "provider-http-invalid-code": {"httpStatus":429, "providerCode":"private upstream detail"},
        "provider-http-unmatched-decimal": {"httpStatus":429, "providerCode":"503"},
    }
    failure.update(metadata[mode])
    emit(response(failure, 3, session_id, session_key))
    time.sleep(5)
elif mode == "context-policy-progress-stop":
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    emit(response({"type":"context-progress", "requestId":request_id,
                   "phase":"summarizing", "coveredCycles":1, "summaryRequests":1}, 3, session_id, session_key))
    while True:
        signal.pause()
elif mode in witness_modes:
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    witness = {"type":"request-witness", "requestId":request_id, "version":1,
               "stage":"transport-responded", "invocation":1, "receiptCount":14, "copies":1}
    if mode == "witness-foreign":
        witness["requestId"] = "other-request"
    elif mode == "witness-count-mismatch":
        witness["receiptCount"] = 13
    elif mode == "witness-out-of-order":
        witness["invocation"] = 2
    if mode == "witness-after-settlement":
        emit(response({"type":"context-settled", "requestId":request_id,
                       "charges":[], "cleanupConfirmed":True}, 3, session_id, session_key))
        emit(response(witness, 4, session_id, session_key))
    else:
        emit(response(witness, 3, session_id, session_key))
        if mode == "witness-replay":
            emit(response(witness, 4, session_id, session_key))
        elif mode == "witness-buffered":
            for sequence in range(4, 154):
                emit(response({"type":"delta", "requestId":request_id, "text":"x"}, sequence, session_id, session_key))
            emit(response({"type":"context-settled", "requestId":request_id,
                           "charges":[], "cleanupConfirmed":True}, 154, session_id, session_key))
            with open(sys.argv[2] + ".flood", "xb"):
                pass
            while not os.path.exists(sys.argv[2] + ".release"):
                time.sleep(0.01)
            emit(response({"type":"result", "requestId":request_id,
                           "text":"x"*150, "finishReason":"stop"}, 155, session_id, session_key))
    time.sleep(5)
elif mode == "context-policy-no-request-policy":
    if "contextPolicy" in request:
        os._exit(14)
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    emit(response({"type":"context-settled", "requestId":request_id,
                   "charges":[], "cleanupConfirmed":True}, 3, session_id, session_key))
    time.sleep(5)
elif mode == "context-policy-unnegotiated-receipt":
    emit(response({"type":"context-settled", "requestId":request_id,
                   "charges":[], "cleanupConfirmed":True}, 2, session_id, session_key))
    time.sleep(5)
elif mode == "context-policy-foreign-receipt":
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    emit(response({"type":"context-settled", "requestId":"other-request",
                   "charges":[], "cleanupConfirmed":True}, 3, session_id, session_key))
    time.sleep(5)
elif mode == "context-policy-confirmed-usage":
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    emit(response({"type":"context-progress", "requestId":request_id,
                   "phase":"summarizing", "coveredCycles":1, "summaryRequests":1}, 3, session_id, session_key))
    emit(response({"type":"context-progress", "requestId":request_id,
                   "phase":"ready", "coveredCycles":1, "summaryRequests":1}, 4, session_id, session_key))
    charge = {"reservedInputTokens":32768, "reservedOutputTokens":1024,
              "reported":{"inputTokens":11, "outputTokens":7, "totalTokens":18}}
    emit(response({"type":"context-settled", "requestId":request_id,
                   "charges":[charge], "cleanupConfirmed":True}, 5, session_id, session_key))
    emit(response({"type":"result", "requestId":request_id, "text":"Hello", "finishReason":"stop"}, 6, session_id, session_key))
    time.sleep(5)
elif mode == "context-policy-cleanup-unconfirmed":
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    emit(response({"type":"context-progress", "requestId":request_id,
                   "phase":"summarizing", "coveredCycles":1, "summaryRequests":1}, 3, session_id, session_key))
    charge = {"reservedInputTokens":32768, "reservedOutputTokens":1024,
              "reported":{"inputTokens":11, "outputTokens":7, "totalTokens":18}}
    emit(response({"type":"context-settled", "requestId":request_id,
                   "charges":[charge], "cleanupConfirmed":False}, 4, session_id, session_key))
    time.sleep(5)
elif mode == "context-policy-settled-child-exit":
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    emit(response({"type":"context-settled", "requestId":request_id,
                   "charges":[], "cleanupConfirmed":True}, 3, session_id, session_key))
    sys.stdout.flush()
    os._exit(1)
elif mode in reasoning_modes:
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    thoughts = ["Thought"] if mode == "reasoning-success" else ["x" * 32768] * 8
    for sequence, thought in enumerate(thoughts, 3):
        emit(response({"type":"reasoning-delta", "requestId":request_id, "text":thought}, sequence, session_id, session_key))
    sequence = 3 + len(thoughts)
    emit(response({"type":"delta", "requestId":request_id, "text":"Answer"}, sequence, session_id, session_key))
    emit(response({"type":"result", "requestId":request_id, "text":"Answer", "finishReason":"stop"}, sequence + 1, session_id, session_key))
    time.sleep(5)
elif mode in reply_modes:
    first = "A.\n" if mode == "reply-with-tool-after-newline" else "A."
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    emit(response({"type":"delta", "requestId":request_id, "text":first}, 3, session_id, session_key))
    sequence = 4
    if mode != "reply-without-tool":
        call_id = "11111111-2222-3333-4444-555555555555"
        emit(response({"type":"tool-call", "requestId":request_id, "callId":call_id,
                       "grantId":request["workspace"]["grantId"], "toolName":"listDirectory",
                       "arguments":{"path":"fixture"}}, sequence, session_id, session_key))
        received = json.loads(unb64(json.loads(sys.stdin.readline())["payload"]))
        if received.get("type") != "tool-result" or received.get("callId") != call_id:
            os._exit(18)
        sequence += 1
    emit(response({"type":"reasoning-delta", "requestId":request_id, "text":"Thought"}, sequence, session_id, session_key))
    emit(response({"type":"delta", "requestId":request_id, "text":"B"}, sequence + 1, session_id, session_key))
    emit(response({"type":"delta", "requestId":request_id, "text":"."}, sequence + 2, session_id, session_key))
    emit(response({"type":"result", "requestId":request_id, "text":first + "B.", "finishReason":"stop"}, sequence + 3, session_id, session_key))
    time.sleep(5)
elif mode == "invalid-tool-calls":
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    for sequence, (reason, preview) in enumerate((("invalid-json", '{"x":x}'),
                                                  ("unknown-tool", "[x]"),
                                                  ("invalid-arguments", "{x}")), 3):
        emit(response({"type":"invalid-tool-call", "requestId":request_id,
                       "reason":reason, "preview":preview}, sequence, session_id, session_key))
    emit(response({"type":"delta", "requestId":request_id, "text":"Answer"}, 6, session_id, session_key))
    emit(response({"type":"result", "requestId":request_id, "text":"Answer", "finishReason":"stop"}, 7, session_id, session_key))
    time.sleep(5)
elif mode == "context-policy-missing-receipt":
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    emit(response({"type":"delta", "requestId":request_id, "text":"Hello"}, 3, session_id, session_key))
    emit(response({"type":"result", "requestId":request_id, "text":"Hello", "finishReason":"stop"}, 4, session_id, session_key))
    time.sleep(5)
elif mode in ("context-policy-duplicate-receipt", "context-policy-postreceipt-delta", "context-policy-postreceipt-tool"):
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    settled = {"type":"context-settled", "requestId":request_id,
               "charges":[], "cleanupConfirmed":True}
    emit(response(settled, 3, session_id, session_key))
    if mode == "context-policy-duplicate-receipt":
        emit(response(settled, 4, session_id, session_key))
    elif mode == "context-policy-postreceipt-delta":
        emit(response({"type":"delta", "requestId":request_id, "text":"late"}, 4, session_id, session_key))
    else:
        emit(response({"type":"tool-call", "requestId":request_id, "callId":"late-call",
                       "grantId":"foreign-grant", "toolName":"readFile", "arguments":{"path":"late"}},
                      4, session_id, session_key))
    time.sleep(5)
else:
    emit(response({"type":"accepted", "requestId":request_id}, 2, session_id, session_key))
    emit(response({"type":"delta", "requestId":request_id, "text":"Hel"}, 3, session_id, session_key))
    emit(response({"type":"delta", "requestId":request_id, "text":"lo"}, 4, session_id, session_key))
    if mode in ("context-policy-success", "context-policy-expanded-success"):
        emit(response({"type":"context-settled", "requestId":request_id,
                       "charges":[], "cleanupConfirmed":True}, 5, session_id, session_key))
    result = {"type":"result", "requestId":request_id, "text":"Hello", "finishReason":"stop"}
    if mode in ("success", "success-with-lifetime"):
        result["usage"] = {"inputTokens":12, "outputTokens":7, "totalTokens":19}
    elif mode == "zero-usage":
        result["usage"] = {"inputTokens":0, "outputTokens":0, "totalTokens":0}
    elif mode == "usage-null":
        result["usage"] = None
    elif mode == "usage-empty":
        result["usage"] = {}
    elif mode == "usage-unknown":
        result["usage"] = {"inputTokens":1, "cachedTokens":1}
    elif mode == "usage-negative":
        result["usage"] = {"inputTokens":-1}
    elif mode == "usage-fractional":
        result["usage"] = {"outputTokens":1.5}
    elif mode == "usage-overflow":
        result["usage"] = {"totalTokens":1000000001}
    emit(response(result, 6 if mode in ("context-policy-success", "context-policy-expanded-success") else 5, session_id, session_key))
    time.sleep(5)
"""#
}

private final class NativeRuntimeSequenceLocator: NativeRuntimeExecutableLocating, @unchecked Sendable {
    private let lock = NSLock()
    private var locations: [NativeRuntimeExecutableLocation]

    init(_ locations: [NativeRuntimeExecutableLocation]) {
        self.locations = locations
    }

    func locate() throws -> NativeRuntimeExecutableLocation {
        let location = lock.withLock { locations.isEmpty ? nil : locations.removeFirst() }
        guard let location else { throw NativeRuntimeStarvationTestError.missingLocation }
        return location
    }
}

private final class NativeRuntimeErrorProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: NativeRuntimeError?
    var value: NativeRuntimeError? { lock.withLock { stored } }
    func set(_ value: NativeRuntimeError?) { lock.withLock { stored = value } }
}

private final class NativeRuntimeEventProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [NativeRuntimeEvent] = []
    private var storedError: NativeRuntimeError?
    var events: [NativeRuntimeEvent] { lock.withLock { storedEvents } }
    var error: NativeRuntimeError? { lock.withLock { storedError } }
    func append(_ event: NativeRuntimeEvent) { lock.withLock { storedEvents.append(event) } }
    func setError(_ error: NativeRuntimeError?) { lock.withLock { storedError = error } }
}

private final class NativeRuntimeCountProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var value: Int { lock.withLock { stored } }
    func increment() { lock.withLock { stored += 1 } }
}

private final class NativeRuntimeCleanupStateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: NativeRuntimeCleanupState?
    var value: NativeRuntimeCleanupState? { lock.withLock { stored } }
    func set(_ value: NativeRuntimeCleanupState) { lock.withLock { stored = value } }
}

private enum NativeRuntimeStarvationTestError: Error {
    case missingLocation
    case timedOut
    case lifetimeObservationFailed(Int32)
    case lifetimeReleaseTimedOut
}
