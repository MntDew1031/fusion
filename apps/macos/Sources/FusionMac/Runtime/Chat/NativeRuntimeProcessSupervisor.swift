import Darwin
import Foundation
import FusionCore
import OSLog

/// One request owns one exact child process. It communicates only through
/// inherited stdin/stdout pipes: no shell, socket, public listener, ambient
/// provider secret, project root, or file capability is supplied.
actor NativeRuntimeProcessSupervisor: NativeChatRuntime {
    private static let lifecycleLogger = Logger(
        subsystem: "com.obsidian-raven.fusion.mac.app",
        category: "NativeRuntime"
    )

    /// The actor owns every mutation. Detached tasks may carry this identity
    /// back to the actor, but never read or write its fields themselves.
    private final class Run: @unchecked Sendable {
        let request: NativeRuntimeGenerateRequest
        let admission: NativeRuntimeRunAdmission
        let contextAccounting: NativeRuntimeContextAccounting
        let binding: NativeWorkspaceRunBinding?
        let commands: NativeLocalCommandOwnership?
        var ownedTasks: [Task<Void, Never>] = []
        let spawnDescriptors = NativeRuntimeSpawnDescriptorOwner()
        var childEndsClosed = false
        var childEndsAttempted = false
        let continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation
        let input: Pipe
        let output: Pipe
        let io: NativeRuntimePipeIO
        let cancellation: NativeRuntimeCancellationToken
        var child: NativeRuntimeChildProcess?
        var childExitObservation: NativeRuntimeChildExitObservation?
        var outputReachedEOF = false
        var bootstrapSecret: Data?
        let authenticationRequestID = UUID().uuidString.lowercased()
        var decoder = NativeBoundedJSONLineDecoder()
        var outputBytes = 0
        var reportedModelID: String?
        var accumulatedText = ""
        var pendingReplyToolBoundary = false
        // Keep the exact wire text for terminal validation once display text diverges.
        var accumulatedWireText: String?
        var sessionKey: Data?
        var sessionID: String?
        var authenticationSubmitted = false
        var ready = false
        var requestSequence = 0
        var responseSequence = 0
        var submitted = false
        var submittedAt: ContinuousClock.Instant?
        var accepted = false
        var terminal = false
        var outputTask: Task<Void, Never>?
        var exitTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
        var timerEpoch = UUID()
        var timeoutDeadline = ContinuousClock.now
        var remainingGeneration: Duration
        var generationStartedAt = ContinuousClock.now
        enum ApprovalPhase { case unused, waiting, resumed }
        var approvalPhase = ApprovalPhase.unused
        var approvalStartedAt: ContinuousClock.Instant?
        enum ExecutionPhase { case unused, running, finished }
        var executionPhase = ExecutionPhase.unused
        var executionStartedAt: ContinuousClock.Instant?
        let toolHandler: NativeWorkspaceToolHandler?
        var pendingToolCall: NativeWorkspaceToolCall?
        var pendingCommandToken: UUID?
        var pendingToolTask: Task<Void, Never>?
        var historyDelivery: Task<Void, Error>?
        var awaitingHistoryTerminal = false
        var pendingBrowserCall: NativeBrowserToolCall?
        var pendingBrowserTask: Task<Void, Never>?
        var pendingMemoryCall: NativeMemoryToolCall?
        var pendingMemoryTask: Task<Void, Never>?
        var pendingExtensionCall: NativeExtensionToolCall?
        var pendingExtensionTask: Task<Void, Never>?
        var extensionCallCount = 0
        var skillLoadCount = 0
        var memoryCallCount = 0
        var memoryResultBytes = 0
        var browserCallCount = 0
        var browserResultBytes = 0
        var seenToolCallIDs: Set<String> = []
        var toolCallCount = 0
        var invalidToolCallCount = 0
        var toolResultBytes = 0
        var readContextBytes = 0

        init(request: NativeRuntimeGenerateRequest, admission: NativeRuntimeRunAdmission, binding: NativeWorkspaceRunBinding?,
             continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation,
             input: Pipe, output: Pipe, io: NativeRuntimePipeIO, bootstrapSecret: Data,
             cancellation: NativeRuntimeCancellationToken,
             toolHandler: NativeWorkspaceToolHandler?, contextAccounting: NativeRuntimeContextAccounting) {
            self.request = request
            self.contextAccounting = contextAccounting
            self.admission = admission
            self.binding = binding
            self.commands = binding.map { NativeLocalCommandOwnership(publicationFence: $0.publicationFence) }
            self.decoder = NativeBoundedJSONLineDecoder(maximumBytes: request.workspace == nil && !request.usesGenerationIdleTimeout ? NativeRuntimeProtocolV3.maximumGeneralResponseFrameBytes : NativeRuntimeProtocolV3.maximumFrameBytes)
            self.remainingGeneration = request.timeout
            self.continuation = continuation
            self.input = input
            self.output = output
            self.io = io
            self.bootstrapSecret = bootstrapSecret
            self.cancellation = cancellation
            self.toolHandler = toolHandler
        }
    }

    private let locator: any NativeRuntimeExecutableLocating
    private let localNetworkProbe: NativeLocalNetworkProbe?
    private let invalidToolCalls: NativeInvalidToolCallStore
    private var starting: NativeRuntimeRunAdmission?
    private var active: Run?
    private nonisolated let registrations = NativeRuntimeRunRegistry()

    init(locator: any NativeRuntimeExecutableLocating, localNetworkProbe: NativeLocalNetworkProbe? = nil,
         invalidToolCalls: NativeInvalidToolCallStore = .shared) {
        self.locator = locator
        self.invalidToolCalls = invalidToolCalls
        self.localNetworkProbe = localNetworkProbe
    }

    nonisolated func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool {
        NativeLocalProviderKind.localCases.contains(request.provider.kind)
    }

    nonisolated func supportsBrowserOpening(for provider: NativeLocalProviderKind) -> Bool {
        NativeLocalProviderKind.localCases.contains(provider)
    }

    nonisolated func prepareRun(for request: NativeRuntimeGenerateRequest,
                                toolHandler: NativeWorkspaceToolHandler?,
                                subscriptionBinding: NativeSubscriptionRunBinding?,
                                workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        let ticket = try reserveRun(requestID: request.requestID)
        let accounting = NativeRuntimeContextAccounting(requestID: request.requestID, policy: request.contextPolicy,
            criticalStateExpectation: request.criticalStateExpectation)
        return NativePreparedRuntimeRun(requestID: request.requestID,
            start: { [self, ticket] in events(for: request, ticket: ticket,
                toolHandler: toolHandler, subscriptionBinding: subscriptionBinding, workspaceBinding: workspaceBinding,
                contextAccounting: accounting) },
            cancel: {
                request.browserBinding?.cancel(); ticket.requestCancellation()
                request.memoryBinding?.cancel()
                accounting.freeze()
            },
            cleanup: { await ticket.cleanup($0) },
            acknowledge: { ticket.acknowledgeCleanup() },
            contextAccounting: {
                let snapshot = accounting.snapshot
                return request.contextPolicy == nil && snapshot.ollamaContext == nil ? nil : snapshot
            })
    }

    nonisolated func reserveRun(requestID: String) throws -> NativeRuntimeRunTicket {
        makeTicket(try registrations.reserve(requestID, legacy: false))
    }
    private nonisolated func makeTicket(_ admission: NativeRuntimeRunAdmission) -> NativeRuntimeRunTicket {
        NativeRuntimeRunTicket(admission: admission,
            observe: { [self, admission] mode in await observeCleanup(admission, mode: mode) },
            acknowledge: { [registrations, admission] in registrations.acknowledge(admission) })
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, toolHandler: nil)
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, toolHandler: toolHandler, subscriptionBinding: nil, workspaceBinding: nil)
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                            subscriptionBinding: NativeSubscriptionRunBinding?, workspaceBinding: NativeWorkspaceRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        do {
            let ticket = makeTicket(try registrations.reserve(request.requestID, legacy: true))
            return events(for: request, ticket: ticket, toolHandler: toolHandler,
                          subscriptionBinding: subscriptionBinding, workspaceBinding: workspaceBinding)
        } catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest, ticket: NativeRuntimeRunTicket,
                            toolHandler: NativeWorkspaceToolHandler? = nil,
                            subscriptionBinding: NativeSubscriptionRunBinding? = nil,
                            workspaceBinding: NativeWorkspaceRunBinding? = nil) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, ticket: ticket, toolHandler: toolHandler,
               subscriptionBinding: subscriptionBinding, workspaceBinding: workspaceBinding,
               contextAccounting: NativeRuntimeContextAccounting(requestID: request.requestID, policy: request.contextPolicy,
                    criticalStateExpectation: request.criticalStateExpectation))
    }
    private nonisolated func events(for request: NativeRuntimeGenerateRequest, ticket: NativeRuntimeRunTicket,
                            toolHandler: NativeWorkspaceToolHandler?,
                            subscriptionBinding: NativeSubscriptionRunBinding?,
                            workspaceBinding: NativeWorkspaceRunBinding?,
                            contextAccounting: NativeRuntimeContextAccounting) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        let admission = ticket.reservation
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(NativeRuntimeProtocolV1.maximumBufferedEvents)) { continuation in
            guard registrations.contains(admission), admission.requestID == request.requestID else {
                contextAccounting.freeze()
                continuation.finish(throwing: NativeRuntimeError.unsafeCapabilities); return
            }
            guard admission.activate() else {
                contextAccounting.freeze()
                continuation.finish(throwing: admission.cancellation.isCancelled ? NativeRuntimeError.cancelled : .busy); return
            }
            admission.installCancellationAction {
                request.browserBinding?.cancel()
                request.memoryBinding?.cancel()
                workspaceBinding?.cancellationIntent.cancel()
                workspaceBinding?.publicationFence.revoke()
            }
            continuation.onTermination = { [weak self, admission] termination in
                guard case .cancelled = termination else { return }
                request.browserBinding?.cancel()
                request.memoryBinding?.cancel()
                admission.cancel()
                contextAccounting.freeze()
                Task { _ = await self?.observeCleanup(admission, mode: .cancel) }
            }
            // The activation obligation exists before task creation. The latch
            // prevents start/retirement from outrunning exact task attachment.
            let latch = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let task = Task { [self, admission] in
                for await _ in latch.stream { break }
                await start(request, continuation: continuation, admission: admission,
                            toolHandler: toolHandler, subscriptionBinding: subscriptionBinding,
                            binding: workspaceBinding, contextAccounting: contextAccounting)
            }
            admission.installStartTask(task)
            latch.continuation.yield(()); latch.continuation.finish()
            if admission.legacy {
                Task.detached { [registrations, admission] in
                    await task.value
                    while admission.cleanupOwner.state == .pending {
                        do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                    }
                    // Legacy streams have no public ticket owner. Retire their
                    // capacity only after exact physical settlement, never on a
                    // completed stream or timeout. Unknown stays quarantined.
                    _ = registrations.acknowledge(admission)
                }
            }
        }
    }
    nonisolated func cancel(requestID: String) async {
        guard let admission = registrations.legacyCancellation(requestID) else { return }
        admission.cancel()
        _ = await observeCleanup(admission, mode: .cancel)
    }
    func cleanup(requestID: String, mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
        guard let admission = registrations.lookup(requestID) else { return .ownershipUnknown }
        if case .cancel = mode { admission.cancel() }
        return observeCleanup(admission, mode: mode)
    }
    private func observeCleanup(_ admission: NativeRuntimeRunAdmission, mode: NativeRuntimeCleanupMode) -> NativeRuntimeCleanupState {
        if case .cancel = mode {
            admission.cancel()
            if let run = active, run.admission === admission, !run.terminal {
                if run.submitted, run.ready {
                    do {
                        try sendAuthenticated(NativeRuntimeWireCodec.cancel(targetRequestID: admission.requestID), run: run, isCancellationFrame: true)
                    } catch {
                        finish(run, error: .writeFailed)
                        return admission.cleanupOwner.state
                    }
                }
                finish(run, error: .cancelled)
            } else if !admission.wasActivated {
                finishUnlaunched(admission)
            }
        }
        return admission.cleanupOwner.state
    }
    private func finishUnlaunched(_ admission: NativeRuntimeRunAdmission) {
        admission.close()
        admission.cleanupOwner.begin(tasks: admission.activationTask.map { [$0] } ?? [], finalObservation: { .settled })
    }

    private func start(
        _ request: NativeRuntimeGenerateRequest,
        continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation,
        admission: NativeRuntimeRunAdmission,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        binding: NativeWorkspaceRunBinding?,
        contextAccounting: NativeRuntimeContextAccounting
    ) async {
        var handedOff = false
        defer { if !handedOff { contextAccounting.freeze(); finishUnlaunched(admission) } }
        let cancellation = admission.cancellation
        guard !cancellation.isCancelled, !admission.isClosed else {
            continuation.finish(throwing: NativeRuntimeError.cancelled)
            return
        }
        guard active == nil, starting == nil else {
            continuation.finish(throwing: NativeRuntimeError.busy)
            return
        }
        guard NativeLocalProviderKind.localCases.contains(request.provider.kind), subscriptionBinding == nil,
              binding == nil || binding?.configuration == request.workspace else {
            continuation.finish(throwing: NativeRuntimeError.unsafeCapabilities); return
        }
        guard request.workspace == nil || toolHandler != nil || binding != nil else {
            continuation.finish(throwing: NativeRuntimeError.invalidRequest("Agent access is unavailable.")); return
        }
        guard request.memory == request.memoryBinding?.configuration else {
            continuation.finish(throwing: NativeRuntimeError.unsafeCapabilities); return
        }
        do { try NativeRuntimeWireCodec.preflight(request) }
        catch {
            continuation.finish(throwing: error)
            return
        }
        let location: NativeRuntimeExecutableLocation
        do { location = try locator.locate() }
        catch {
            continuation.finish(throwing: NativeRuntimeError.runtimeUnavailable)
            return
        }
        guard location.executableURL.isFileURL,
              location.executableURL.path.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: location.executableURL.path),
              location.arguments.count <= 32,
              location.arguments.allSatisfy({ $0.utf8.count <= 4_096 }),
              location.currentDirectoryURL.map({ $0.isFileURL && $0.path.hasPrefix("/") }) ?? true else {
            continuation.finish(throwing: NativeRuntimeError.runtimeUnavailable)
            return
        }

        // Settle macOS local-network identity before sending any provider body.
        // This is bounded and payload-free, never a retry of generation or tools.
        starting = admission
        defer { if starting === admission { starting = nil } }
        if let localNetworkProbe, let url = URL(string: request.provider.baseUrl) {
            _ = await localNetworkProbe.check(url: url, waitForConnectivity: true)
        }
        guard !cancellation.isCancelled, !admission.isClosed, !Task.isCancelled else {
            continuation.finish(throwing: NativeRuntimeError.cancelled)
            return
        }

        let bootstrapSecret: Data
        do { bootstrapSecret = try NativeRuntimeWireCodec.makeBootstrapSecret() }
        catch {
            continuation.finish(throwing: NativeRuntimeError.runtimeUnavailable)
            return
        }

        let input = Pipe(), output = Pipe()
        let io: NativeRuntimePipeIO
        do {
            io = try NativeRuntimePipeIO(readHandle: output.fileHandleForReading,
                                         writeHandle: input.fileHandleForWriting)
        } catch {
            var confirmed = true
            for handle in [input.fileHandleForReading, input.fileHandleForWriting,
                           output.fileHandleForReading, output.fileHandleForWriting] {
                do { try handle.close() } catch { confirmed = false }
            }
            let observation: NativeRuntimeCleanupState = confirmed ? .settled : .ownershipUnknown
            admission.close(); handedOff = true
            admission.cleanupOwner.begin(tasks: admission.activationTask.map { [$0] } ?? []) {
                withExtendedLifetime((input, output)) { observation }
            }
            continuation.finish(throwing: NativeRuntimeError.launchFailed)
            return
        }
        let run = Run(
            request: request, admission: admission, binding: binding,
            continuation: continuation,
            input: input,
            output: output,
            io: io,
            bootstrapSecret: bootstrapSecret,
            cancellation: cancellation,
            toolHandler: toolHandler ?? binding?.handler, contextAccounting: contextAccounting
        )
        if let task = admission.activationTask { run.ownedTasks.append(task) }
        active = run
        request.memoryBinding?.onRevoked { [weak self, weak run] in
            guard let run else { return }
            Task { await self?.memorySelectionDidRevoke(run) }
        }
        handedOff = true
        guard !run.cancellation.isCancelled else {
            finish(run, error: .cancelled)
            return
        }
        do {
            let spawned = try admission.authorizeLaunch { try spawn(
                location: location,
                bootstrapSecret: bootstrapSecret,
                input: input,
                output: output,
                descriptors: run.spawnDescriptors
            ) }
            run.child = spawned.child
            run.childEndsClosed = spawned.pipeEndsClosed
            run.childEndsAttempted = true
        }
        catch {
            close(run)
            finish(run, error: (error as? NativeRuntimeError) ?? .launchFailed)
            return
        }

        guard let child = run.child else {
            finish(run, error: .launchFailed)
            return
        }
        run.outputTask = Task.detached { [weak self, weak run] in
            guard let run else { return }
            defer { run.io.closeReadAfterReaderExit() }
            do {
                while let data = try run.io.readChunk(isCancelled: {
                    Task.isCancelled || run.cancellation.isCancelled
                }) {
                    await self?.receive(data, run: run)
                }
                await self?.outputEnded(run: run)
            } catch {
                await self?.readFailed(run: run, error: error)
            }
        }
        if let task = run.outputTask { run.ownedTasks.append(task) }
        run.exitTask = Task.detached { [weak self, weak run] in
            let observation = child.waitForExit()
            guard let run else { return }
            await self?.childExited(run: run, observation: observation)
        }
        if let task = run.exitTask { run.ownedTasks.append(task) }
        guard !run.cancellation.isCancelled else {
            finish(run, error: .cancelled)
            return
        }
        run.generationStartedAt = .now
        armTimeout(run, duration: run.remainingGeneration)
    }

    private func receive(_ data: Data, run: Run) {
        guard active === run, !run.terminal else { return }
        for event in run.decoder.feed(data) {
            switch event {
            case .oversizedFrame:
                finish(run, error: NativeRuntimeError.frameTooLarge)
                return
            case .line(let line):
                handle(line, run: run)
                if run.terminal { return }
            }
        }
    }

    private func handle(_ data: Data, run: Run) {
        guard !run.awaitingHistoryTerminal else {
            finish(run, error: .unexpectedEvent("after-terminal")); return
        }
        guard !run.cancellation.isCancelled else {
            finish(run, error: .cancelled)
            return
        }
        let header: NativeRuntimeFrameHeader
        do { header = try NativeRuntimeWireCodec.decodeHeader(data) }
        catch {
            finish(run, error: run.authenticationSubmitted ? .authenticationFailed : .malformedResponse)
            return
        }
        guard header.protocolName == NativeRuntimeProtocolV1.name else {
            finish(run, error: .authenticationFailed)
            return
        }
        guard header.version == NativeRuntimeProtocolV1.version else {
            finish(run, error: .unsupportedVersion(header.supportedVersion))
            return
        }

        if !run.authenticationSubmitted {
            guard !run.cancellation.isCancelled else {
                finish(run, error: .cancelled)
                return
            }
            if header.type == "handshake-failure" {
                let error: NativeRuntimeError = header.code == "unsupported-version"
                    ? .unsupportedVersion(header.supportedVersion)
                    : .authenticationFailed
                finish(run, error: error)
                return
            }
            guard header.type == "challenge" else {
                finish(run, error: .authenticationFailed)
                return
            }
            do {
                guard let bootstrapSecret = run.bootstrapSecret else {
                    throw NativeRuntimeError.authenticationFailed
                }
                let challenge = try NativeRuntimeWireCodec.decodeChallenge(data)
                let material = try NativeRuntimeWireCodec.authentication(
                    bootstrapSecret: bootstrapSecret,
                    requestID: run.authenticationRequestID,
                    childNonce: challenge.childNonce
                )
                try run.io.write(NativeRuntimeWireCodec.authenticate(
                    requestID: run.authenticationRequestID,
                    material: material
                ), isCancelled: { run.cancellation.isCancelled })
                run.sessionKey = material.sessionKey
                run.sessionID = material.sessionID
                run.authenticationSubmitted = true
                eraseBootstrapSecret(run)
            } catch {
                finish(run, error: (error as? NativeRuntimeError) ?? .authenticationFailed)
            }
            return
        }

        if header.type == "challenge" {
            finish(run, error: .replayedHandshake)
            return
        }
        guard let sessionKey = run.sessionKey, let sessionID = run.sessionID else {
            finish(run, error: .authenticationFailed)
            return
        }
        let expectedSequence = run.responseSequence + 1
        let envelope: NativeRuntimeOutputEnvelope
        do {
            envelope = try NativeRuntimeWireCodec.decodeAuthenticatedResponse(
                data,
                sessionKey: sessionKey,
                expectedSessionID: sessionID,
                expectedSequence: expectedSequence
            )
            run.responseSequence = expectedSequence
        } catch let error as NativeRuntimeError {
            finish(run, error: error)
            return
        } catch {
            finish(run, error: .authenticationFailed)
            return
        }

        if !run.ready {
            guard envelope.type == "ready",
                  envelope.requestID == run.authenticationRequestID,
                  envelope.sessionID == sessionID else {
                finish(run, error: .authenticationFailed)
                return
            }
            guard let capabilities = envelope.capabilities, capabilities.isAllowed,
                  run.request.browser.map({ requested in
                      capabilities.browserTools.map { offered in
                          offered.isAllowed && requested.tools.allSatisfy(offered.toolNames.contains)
                      } == true
                  }) ?? true,
                  run.request.extensionBinding == nil || capabilities.extensionTools?.isAllowed == true else {
                finish(run, error: .unsafeCapabilities)
                return
            }
            if let contextPolicy = run.request.contextPolicy,
               envelope.limits?.contextPolicy?.supports(contextPolicy) != true {
                // The authenticated runtime has not promised to apply this exact
                // accounting contract. Refuse before consuming a request sequence
                // or placing any generate bytes on its stdin.
                finish(run, error: .unsupportedContextPolicy)
                return
            }
            if let maximumTurnOutputTokens = run.request.maximumTurnOutputTokens,
               envelope.limits?.turnOutputBudget?.supports(maximumTurnOutputTokens) != true {
                finish(run, error: .unsupportedTurnOutputBudget)
                return
            }
            if run.request.criticalStateExpectation != nil,
               envelope.limits?.criticalStateWitness?.version != 1 {
                finish(run, error: .runtimeFailure(code: "critical-state-witness-unsupported",
                    message: "This runtime cannot verify critical tool states. Update the matching runtime before sending."))
                return
            }
            guard !run.cancellation.isCancelled else {
                finish(run, error: .cancelled)
                return
            }
            do {
                run.ready = true
                if let binding = run.request.memoryBinding {
                    let task = Task { [weak self] in
                        do {
                            let context = try await binding.loadPinnedContext()
                            await self?.submitMemoryGenerate(run: run, binding: binding, context: context)
                        } catch { await self?.finish(run, error: .cancelled) }
                    }
                    run.ownedTasks.append(task)
                } else {
                    run.submittedAt = .now
                    let payload = try NativeRuntimeWireCodec.generate(run.request)
                    let frame = try prepareAuthenticatedFrame(payload, run: run,
                        allowExpandedFrame: run.request.expandedFrameAuthorization != nil || !run.request.attachments.isEmpty)
                    try publishComposerFrame(frame, run: run)
                    run.submitted = true
                }
            } catch {
                finish(run, error: (error as? NativeRuntimeError) ?? .writeFailed)
            }
            return
        }

        guard run.submitted else {
            finish(run, error: .unexpectedEvent(envelope.type))
            return
        }
        guard !run.cancellation.isCancelled else { finish(run, error: .cancelled); return }
        if envelope.type == "ready" {
            finish(run, error: .replayedHandshake)
            return
        }
        guard let responseID = envelope.requestID else {
            finish(run, error: NativeRuntimeError.malformedResponse)
            return
        }
        guard responseID == run.request.requestID else {
            finish(run, error: NativeRuntimeError.foreignResponse(
                expected: run.request.requestID, actual: responseID
            ))
            return
        }

        // A settlement closes all generation/tool publication for this exact
        // request. Only a terminal frame may follow it; no successor is implied.
        if run.contextAccounting.snapshot.hasConfirmedSettlement,
           !["result", "failure"].contains(envelope.type) {
            finish(run, error: .unexpectedEvent(envelope.type)); return
        }
        switch envelope.type {
        case "request-witness":
            guard run.accepted, run.pendingToolCall == nil, run.pendingBrowserCall == nil, run.pendingMemoryCall == nil, run.pendingExtensionCall == nil,
                  let witness = envelope.requestWitness else {
                finish(run, error: .unexpectedEvent(envelope.type)); return
            }
            do { try run.contextAccounting.record(witness: witness) }
            catch { finish(run, error: .malformedResponse); return }
            // Retain before the bounded stream can drop a presentation event.
            yield(.requestWitness(witness), run: run)
        case "context-progress":
            guard run.accepted, run.pendingToolCall == nil, run.pendingBrowserCall == nil, run.pendingMemoryCall == nil, run.pendingExtensionCall == nil,
                  let progress = envelope.contextProgress else {
                finish(run, error: .unexpectedEvent(envelope.type)); return
            }
            do { try run.contextAccounting.record(progress: progress) }
            catch { finish(run, error: .malformedResponse); return }
            // Store before yielding: the bounded event buffer may drop events.
            yield(.contextProgress(progress), run: run)
        case "context-settled":
            guard run.accepted, run.pendingToolCall == nil, run.pendingBrowserCall == nil, run.pendingMemoryCall == nil, run.pendingExtensionCall == nil,
                  let settlement = envelope.contextSettlement else {
                finish(run, error: .unexpectedEvent(envelope.type)); return
            }
            do { try run.contextAccounting.record(settlement: settlement) }
            catch { finish(run, error: .malformedResponse); return }
            guard settlement.cleanupConfirmed else {
                finish(run, error: .runtimeFailure(code: "context-cleanup-incomplete",
                    message: "Context processing could not confirm cleanup. This run has been stopped.")); return
            }
            yield(.contextSettled(settlement), run: run)
        case "accepted":
            guard !run.accepted else {
                finish(run, error: NativeRuntimeError.unexpectedEvent(envelope.type)); return
            }
            run.accepted = true
            yield(.accepted, run: run)
        case "model-route":
            guard run.accepted, run.request.provider.networkRoute != nil,
                  let path = envelope.routePath, let trigger = envelope.routeTrigger else {
                finish(run, error: .unexpectedEvent(envelope.type)); return
            }
            Self.lifecycleLogger.notice("Model request path=\(path, privacy: .public) trigger=\(trigger, privacy: .public)")
        case "invalid-tool-call":
            guard run.accepted, !run.terminal, run.invalidToolCallCount < 3,
                  let diagnostic = envelope.invalidToolCall else {
                finish(run, error: .unexpectedEvent(envelope.type)); return
            }
            run.invalidToolCallCount += 1
            invalidToolCalls.append(diagnostic)
        case "model-progress":
            guard run.accepted, run.request.usesGenerationIdleTimeout,
                  run.pendingToolCall == nil, run.pendingBrowserCall == nil,
                  run.pendingMemoryCall == nil, run.pendingExtensionCall == nil,
                  run.approvalPhase != .waiting, run.executionPhase != .running else {
                finish(run, error: .unexpectedEvent(envelope.type)); return
            }
            _ = generationProgress(run)
        case "delta", "reasoning-delta":
            guard run.accepted, let text = envelope.text, !text.isEmpty else {
                finish(run, error: NativeRuntimeError.malformedResponse); return
            }
            guard generationProgress(run) else { return }
            let firstText = run.accumulatedText.isEmpty
            let reasoning = envelope.type == "reasoning-delta"
            var visibleText = text
            if !reasoning {
                if run.pendingReplyToolBoundary, !firstText, run.accumulatedText.utf8.last != 0x0A {
                    if run.accumulatedWireText == nil { run.accumulatedWireText = run.accumulatedText }
                    visibleText = "\n\n" + text
                }
                run.pendingReplyToolBoundary = false
                run.accumulatedWireText?.append(text)
            }
            guard addOutput(visibleText, run: run, isReasoning: reasoning) else { return }
            if firstText, let submittedAt = run.submittedAt {
                let elapsed = submittedAt.duration(to: .now).components
                let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
                Self.lifecycleLogger.notice("native first text request=\(run.request.requestID, privacy: .public) elapsedMs=\(milliseconds, privacy: .public)")
            }
            yield(reasoning ? .reasoningDelta(text) : .delta(visibleText), run: run)
        case "browser-tool-call":
            handleBrowserCall(envelope, run: run)
        case "memory-tool-call":
            handleMemoryCall(envelope, run: run)
        case "extension-tool-call":
            handleExtensionCall(envelope, run: run)
        case "tool-call":
            handleToolCall(envelope, run: run)
        case "result":
            guard run.request.contextPolicy == nil || run.contextAccounting.snapshot.hasConfirmedSettlement else {
                finish(run, error: .runtimeFailure(code: "context-settlement-missing",
                    message: "The runtime did not confirm context accounting. This run has been stopped.")); return
            }
            guard run.pendingToolCall == nil, run.pendingBrowserCall == nil, run.pendingMemoryCall == nil, run.pendingExtensionCall == nil else {
                finish(run, error: .unexpectedEvent(envelope.type)); return
            }
            guard run.accepted, let text = envelope.text else {
                finish(run, error: NativeRuntimeError.malformedResponse); return
            }
            if let readback = envelope.ollamaContext {
                guard run.request.provider.kind == .ollama else {
                    finish(run, error: .malformedResponse); return
                }
                do { try run.contextAccounting.record(ollamaContext: readback) }
                catch { finish(run, error: .malformedResponse); return }
            }
            if let reportedModelID = envelope.reportedModelID {
                guard run.request.inferenceProfile == nil,
                      NativeProviderAutomaticModel.isSelected(provider: run.request.provider.kind,
                          modelID: run.request.provider.modelId) else {
                    finish(run, error: NativeRuntimeError.malformedResponse); return
                }
                run.reportedModelID = reportedModelID
            }
            if let context = run.request.fileAssistance {
                guard let proposal = envelope.proposal, proposal.matches(context),
                      ["tool-calls", "stop"].contains(envelope.finishReason ?? ""),
                      text.utf8.elementsEqual(run.accumulatedText.utf8),
                      text.utf8.count <= NativeRuntimeProtocolV2.maximumFileTextBytes else {
                    finish(run, error: .malformedResponse); return
                }
                guard run.outputBytes <= NativeRuntimeProtocolV2.maximumOutputBytes - proposal.text.utf8.count else {
                    finish(run, error: .outputTooLarge); return
                }
                run.outputBytes += proposal.text.utf8.count
                finish(run, terminal: .fileProposal(text: text, finishReason: envelope.finishReason,
                    usage: envelope.usage, proposal: proposal))
                return
            }
            guard envelope.proposal == nil else { finish(run, error: .malformedResponse); return }
            let finalText: String
            if run.accumulatedText.isEmpty {
                guard addOutput(text, run: run, isReasoning: envelope.type == "reasoning-delta") else { return }
                finalText = text
            } else if text.isEmpty {
                finalText = run.accumulatedText
            } else if text.utf8.elementsEqual((run.accumulatedWireText ?? run.accumulatedText).utf8) {
                finalText = run.accumulatedText
            } else {
                finish(run, error: NativeRuntimeError.malformedResponse); return
            }
            finish(run, terminal: .completed(
                text: finalText,
                finishReason: envelope.finishReason,
                usage: envelope.usage
            ))
        case "failure":
            guard run.pendingToolCall == nil, run.pendingBrowserCall == nil, run.pendingMemoryCall == nil, run.pendingExtensionCall == nil else {
                finish(run, error: .unexpectedEvent(envelope.type)); return
            }
            let code = envelope.code ?? "provider-failure"
            let message = envelope.message ?? "The local model provider could not complete this request."
            let provider = envelope.providerFailure
            if let provider {
                Self.lifecycleLogger.notice("Model server failure\(provider.notice, privacy: .public)")
            }
            let error: NativeRuntimeError
            switch code {
            case "busy": error = .busy
            case "cancelled": error = .cancelled
            case "frame-too-large": error = .frameTooLarge
            case "output-too-large": error = .outputTooLarge
            case "timeout": error = provider?.providerOutputObserved == nil ? .timedOut
                : .runtimeFailure(code: code, message: message, provider: provider)
            case "unsupported-version": error = .unsupportedVersion(envelope.supportedVersion)
            default: error = .runtimeFailure(code: code, message: String(message.prefix(512)), provider: provider)
            }
            finish(run, error: error)
        default:
            finish(run, error: NativeRuntimeError.unexpectedEvent(envelope.type))
        }
    }

    private func handleBrowserCall(_ envelope: NativeRuntimeOutputEnvelope, run: Run) {
        guard run.accepted, let binding = run.request.browserBinding,
              let callID = envelope.callID, let grantID = envelope.grantID,
              let toolName = envelope.toolName, let arguments = envelope.browserArguments,
              run.pendingToolCall == nil, run.pendingBrowserCall == nil, run.pendingMemoryCall == nil, run.pendingExtensionCall == nil,
              run.browserCallCount < NativeBrowserToolLimits.maximumCalls,
              !run.seenToolCallIDs.contains(callID) else { finish(run, error: .unsafeCapabilities); return }
        let call = NativeBrowserToolCall(callID: callID, grantID: grantID, toolName: toolName, arguments: arguments)
        do { try call.validate(configuration: binding.configuration) }
        catch { finish(run, error: .unsafeCapabilities); return }
        run.seenToolCallIDs.insert(callID)
        run.browserCallCount += 1
        guard generationProgress(run) else { return }
        run.pendingBrowserCall = call
        run.pendingReplyToolBoundary = true
        let previousHistoryDelivery = run.historyDelivery
        let task = Task { [weak self] in
            let path = await binding.toolActivityPath(for: toolName)
            guard let self, await self.publishBrowserActivity(path: path, run: run, call: call) else { return }
            do {
                // Both tool families wait for the previous durable handoff.
                try await previousHistoryDelivery?.value
                guard await self.mayDispatchBrowser(run: run, call: call) else { return }
                try await binding.chatHistoryBridge?.begin(call)
            } catch {
                await self.toolHistoryAdmissionFailed(run: run)
                return
            }
            guard await self.mayDispatchBrowser(run: run, call: call) else { return }
            do {
                let result = try await binding.execute(call)
                await self.completeBrowserCall(run: run, call: call, result: result)
            } catch {
                await self.failBrowserCall(run: run, call: call, error: (error as? NativeRuntimeError) ?? .malformedResponse)
            }
        }
        run.pendingBrowserTask = task
        run.ownedTasks.append(task)
    }

    private static func extensionActivity(_ call: NativeExtensionToolCall,
                                          binding: NativeExtensionRunBinding) -> (path: String, isSkill: Bool)? {
        if let name = binding.skillName(for: call) { return (name, true) }
        return binding.tool(for: call).map { ("MCP · " + $0.serverName, false) }
    }

    private func handleExtensionCall(_ envelope: NativeRuntimeOutputEnvelope, run: Run) {
        guard run.accepted, let binding = run.request.extensionBinding,
              let call = envelope.extensionCall, let activity = Self.extensionActivity(call, binding: binding),
              run.pendingToolCall == nil, run.pendingBrowserCall == nil, run.pendingMemoryCall == nil,
              run.pendingExtensionCall == nil,
              activity.isSkill ? run.skillLoadCount < NativeSkillLoadLimits.maximumLoads : run.extensionCallCount < 8,
              run.seenToolCallIDs.insert(call.callID).inserted else {
            finish(run, error: .unsafeCapabilities)
            return
        }
        if activity.isSkill { run.skillLoadCount += 1 } else { run.extensionCallCount += 1 }
        guard generationProgress(run) else { return }
        run.pendingExtensionCall = call
        run.pendingReplyToolBoundary = true
        yield(.toolActivity(toolName: call.toolName, path: activity.path), run: run)
        let prior = run.historyDelivery
        let task = Task { [weak self] in
            do { try await prior?.value } catch {
                await self?.completeExtensionCall(run: run, call: call, result: .init(success: false, output: "Extension tool unavailable."))
                return
            }
            let result = await binding.execute(call)
            let current = await binding.isCurrent()
            await self?.completeExtensionCall(run: run, call: call, result: current ? result :
                .init(success: false, output: "Extension tool unavailable."))
        }
        run.pendingExtensionTask = task
        run.ownedTasks.append(task)
    }

    private func completeExtensionCall(run: Run, call: NativeExtensionToolCall, result: NativeWorkspaceToolResult) {
        guard active === run, !run.terminal, !run.cancellation.isCancelled, run.pendingExtensionCall == call else { return }
        do {
            let isSkillResult = run.request.extensionBinding?.skillName(for: call) != nil
            let fits = isSkillResult ? NativeSkillLoadLimits.fits(result.output)
                : result.output.utf8.count <= 16_384 && !result.output.contains("\0")
            let safe = fits
                ? result : .init(success: false, output: "Extension tool unavailable.")
            let payload = try NativeRuntimeWireCodec.extensionToolResult(
                requestID: run.request.requestID, call: call, result: safe)
            let frame = try prepareAuthenticatedFrame(payload, run: run, isSkillResult: isSkillResult)
            try writeAuthenticatedFrame(frame, run: run)
            if let binding = run.request.extensionBinding {
                let delivery = Task { try await binding.recordDelivery(call.callID) }
                run.historyDelivery = delivery
                run.ownedTasks.append(Task { _ = await delivery.result })
            }
            run.pendingExtensionCall = nil
            run.pendingExtensionTask = nil
            guard generationProgress(run) else { return }
        } catch { finish(run, error: (error as? NativeRuntimeError) ?? .writeFailed) }
    }

    private func handleMemoryCall(_ envelope: NativeRuntimeOutputEnvelope, run: Run) {
        guard run.accepted, let binding = run.request.memoryBinding,
              let callID = envelope.callID, let grantID = envelope.grantID,
              let toolName = envelope.toolName, let arguments = envelope.memoryArguments,
              run.pendingToolCall == nil, run.pendingBrowserCall == nil, run.pendingMemoryCall == nil, run.pendingExtensionCall == nil,
              run.memoryCallCount < NativeMemoryToolLimits.maximumCalls,
              !run.seenToolCallIDs.contains(callID) else { finish(run, error: .unsafeCapabilities); return }
        let call = NativeMemoryToolCall(callID: callID, grantID: grantID, toolName: toolName, arguments: arguments)
        do { try call.validateGrant(configuration: binding.configuration) }
        catch { finish(run, error: .unsafeCapabilities); return }
        run.seenToolCallIDs.insert(callID)
        run.memoryCallCount += 1
        guard generationProgress(run) else { return }
        run.pendingMemoryCall = call
        run.pendingReplyToolBoundary = true
        yield(.toolActivity(toolName: toolName, path: "Memory vault"), run: run)
        let task = Task { [weak self] in
            let result = await binding.execute(call)
            await self?.completeMemoryCall(run: run, call: call, result: result)
        }
        run.pendingMemoryTask = task
        run.ownedTasks.append(task)
    }

    private func completeMemoryCall(run: Run, call: NativeMemoryToolCall, result: NativeMemoryToolResult) {
        guard active === run, !run.terminal, !run.cancellation.isCancelled,
              run.pendingMemoryCall == call, let binding = run.request.memoryBinding else { return }
        do {
            func prepare(_ result: NativeMemoryToolResult) throws -> (AuthenticatedFrame, Int) {
                let count = result.output.utf8.count
                guard count <= (result.success ? NativeMemoryToolLimits.maximumResultBytes : 4096),
                      run.memoryResultBytes <= NativeMemoryToolLimits.maximumResultBytesPerTurn - count,
                      !result.output.contains("\0") else { throw NativeRuntimeError.outputTooLarge }
                let payload = try NativeRuntimeWireCodec.memoryToolResult(requestID: run.request.requestID, call: call, result: result)
                let frame = try prepareAuthenticatedFrame(payload, run: run, publicationFence: binding.fence,
                    publicationGrantID: binding.configuration.grantId, allowExpandedWorkspaceContinuation: true)
                return (frame, count)
            }
            let original = try prepare(result)
            let count: Int
            if try binding.grantPublication.publish({ try writeAuthenticatedFrame(original.0, run: run) }) {
                count = original.1
                if result.success, call.toolName == "memory_read", let path = call.arguments.path {
                    binding.recordPublishedRead(path)
                }
            } else {
                let refusal = try prepare(.init(success: false, output: NativeMemoryRunBinding.vaultChangedRefusal))
                try writeAuthenticatedFrame(refusal.0, run: run)
                count = refusal.1
            }
            run.memoryResultBytes += count
            run.pendingMemoryCall = nil
            run.pendingMemoryTask = nil
            guard generationProgress(run) else { return }
        } catch { finish(run, error: (error as? NativeRuntimeError) ?? .writeFailed) }
    }

    private func memorySelectionDidRevoke(_ run: Run) {
        guard active === run, !run.terminal else { return }
        if run.pendingMemoryCall == nil { finish(run, error: .cancelled) }
    }

    private func publishComposerFrame(_ frame: AuthenticatedFrame, run: Run) throws {
        if let publication = run.request.attachmentPublication {
            guard try publication.input.publish({ try writeAuthenticatedFrame(frame, run: run) }) else {
                throw NativeRuntimeError.cancelled
            }
        } else {
            try writeAuthenticatedFrame(frame, run: run)
        }
    }

    private func submitMemoryGenerate(run: Run, binding: NativeMemoryRunBinding,
                                      context: NativeMemoryVault.PinnedContext) {
        guard active === run, run.ready, !run.submitted, !run.terminal, !run.cancellation.isCancelled else { return }
        do {
            try NativeRuntimeWireCodec.preflightComposerBaseline(run.request, memoryContext: context.formatted)
            let payload = try NativeRuntimeWireCodec.generate(run.request, memoryContext: context.formatted)
            let frame = try prepareAuthenticatedFrame(payload, run: run, publicationFence: binding.fence,
                publicationGrantID: binding.configuration.grantId,
                allowExpandedFrame: run.request.expandedFrameAuthorization != nil || !run.request.attachments.isEmpty)
            guard try binding.grantPublication.publish({ try publishComposerFrame(frame, run: run) }) else {
                throw NativeRuntimeError.cancelled
            }
            binding.recordPublishedPins(context.loaded.map(\.path))
            run.submittedAt = .now
            run.submitted = true
        } catch { finish(run, error: (error as? NativeRuntimeError) ?? .writeFailed) }
    }

    private func publishBrowserActivity(path: String, run: Run, call: NativeBrowserToolCall) -> Bool {
        guard mayDispatchBrowser(run: run, call: call) else { return false }
        yield(.toolActivity(toolName: call.toolName, path: path), run: run)
        return mayDispatchBrowser(run: run, call: call)
    }

    private func mayDispatchBrowser(run: Run, call: NativeBrowserToolCall) -> Bool {
        active === run && !run.terminal && !run.cancellation.isCancelled && run.pendingBrowserCall == call
    }

    private func failBrowserCall(run: Run, call: NativeBrowserToolCall, error: NativeRuntimeError) {
        guard active === run, !run.terminal, run.pendingBrowserCall == call else { return }
        finish(run, error: error)
    }

    private func completeBrowserCall(run: Run, call: NativeBrowserToolCall, result: NativeBrowserToolResult) async {
        let history = run.request.browserBinding?.chatHistoryBridge
        do {
            let count = result.output.utf8.count
            guard count <= (result.success ? NativeBrowserToolLimits.maximumResultBytes : 4096),
                  !result.output.contains("\0"),
                  result.success || result.afterDelivery == nil,
                  run.browserResultBytes <= NativeBrowserToolLimits.maximumResultBytesPerTurn - count else {
                throw NativeRuntimeError.outputTooLarge
            }
            let payload = try NativeRuntimeWireCodec.browserToolResult(requestID: run.request.requestID, call: call, result: result)
            run.browserResultBytes += count
            // Retain a validated late observation if its owner still permits
            // storage; neither this commit nor a late result reopens publication.
            try await history?.commit(call, result)
            guard mayDispatchBrowser(run: run, call: call) else {
                try? await history?.resolve(call.callID, .notDelivered)
                finish(run, error: .cancelled)
                return
            }
            let frame: AuthenticatedFrame
            do {
                frame = try prepareAuthenticatedFrame(payload, run: run, browserPermit: result.permit)
            } catch let error as NativeRuntimeError where error == .cancelled {
                try? await history?.resolve(call.callID, .notDelivered)
                throw error
            } catch {
                try? await history?.resolve(call.callID, .uncertain)
                throw error
            }
            do {
                // No suspension separates the permit recheck from pipe I/O.
                try writeAuthenticatedFrame(frame, run: run)
            } catch {
                try? await history?.resolve(call.callID, .uncertain)
                throw error
            }
            let deliveryTask: Task<Void, Error>?
            if history != nil || result.afterDelivery != nil {
                deliveryTask = Task {
                    try await history?.resolve(call.callID, .delivered)
                    if let afterDelivery = result.afterDelivery,
                       self.active === run, !run.terminal, !run.cancellation.isCancelled, result.permit.authorize() {
                        await afterDelivery()
                    }
                }
                run.historyDelivery = deliveryTask
            } else { deliveryTask = nil }
            // Install the barrier before a fast child can request its next tool.
            run.pendingBrowserCall = nil
            run.pendingBrowserTask = nil
            guard generationProgress(run) else { return }
            try await deliveryTask?.value
            if history != nil { yield(.toolReceiptDelivered, run: run) }
        } catch { finish(run, error: (error as? NativeRuntimeError) ?? .writeFailed) }
    }

    private func handleToolCall(_ envelope: NativeRuntimeOutputEnvelope, run: Run) {
        guard run.accepted, let configuration = run.request.workspace,
              let handler = run.toolHandler,
              let callID = envelope.callID, let grantID = envelope.grantID,
              let toolName = envelope.toolName, let arguments = envelope.arguments else {
            finish(run, error: .unsafeCapabilities)
            return
        }
        guard run.pendingToolCall == nil, run.pendingBrowserCall == nil, run.pendingMemoryCall == nil, run.pendingExtensionCall == nil else {
            finish(run, error: .unexpectedEvent("tool-call"))
            return
        }
        guard run.toolCallCount < NativeWorkspaceToolLimits.maximumCalls else {
            finish(run, error: .unsafeCapabilities)
            return
        }
        guard !run.seenToolCallIDs.contains(callID) else {
            finish(run, error: .unexpectedEvent("tool-call"))
            return
        }
        let call = NativeWorkspaceToolCall(
            callID: callID, grantID: grantID, toolName: toolName, arguments: arguments
        )
        do { try call.validate(configuration: configuration) }
        catch let error as NativeRuntimeError {
            finish(run, error: error)
            return
        } catch {
            finish(run, error: .malformedResponse)
            return
        }
        let commandToken = UUID()
        run.seenToolCallIDs.insert(callID)
        run.toolCallCount += 1
        guard generationProgress(run) else { return }
        run.pendingToolCall = call
        run.pendingReplyToolBoundary = true
        run.approvalPhase = .unused
        run.executionPhase = .unused
        yield(.workspaceToolActivity(
            toolName: toolName,
            path: arguments.path,
            usedCalls: run.toolCallCount,
            remainingCalls: NativeWorkspaceToolLimits.maximumCalls - run.toolCallCount
        ), run: run)
        guard active === run, !run.terminal else { return }
        if toolName == "runCommand" {
            guard let commands = run.commands else { finish(run, error: .unsafeCapabilities); return }
            do { try commands.beginCall(call, token: commandToken) }
            catch { finish(run, error: .unsafeCapabilities); return }
            run.pendingCommandToken = commandToken
        }
        let context = NativeWorkspaceToolExecutionContext(
            beginApproval: { [weak self, weak run] in
                guard let self, let run else { throw NativeRuntimeError.cancelled }
                try await self.setApproval(waiting: true, run: run, call: call)
            },
            endApproval: { [weak self, weak run] in
                guard let self, let run else { throw NativeRuntimeError.cancelled }
                try await self.setApproval(waiting: false, run: run, call: call)
            },
            beginExecution: { [weak self, weak run] in
                guard let self, let run else { throw NativeRuntimeError.cancelled }
                try await self.setExecution(started: true, run: run, call: call)
            },
            endExecution: { [weak self, weak run] in
                guard let self, let run else { throw NativeRuntimeError.cancelled }
                try await self.setExecution(started: false, run: run, call: call)
            },
            registerCommandSettlement: { [commands = run.commands] value in
                commands?.register(value, token: commandToken)
            },
            registerCommandProbeSettlement: { [commands = run.commands] value in
                commands?.register(value, token: commandToken, readOnlyProbe: true)
            },
            reviewBridge: run.binding?.chatHistoryBridge?.review
        )
        let previousHistoryDelivery = run.historyDelivery
        run.pendingToolTask = Task { [weak self] in
            do {
                // The child may request another tool as soon as the pipe write
                // finishes. Do not dispatch it until prior durable delivery
                // settlement succeeds; a failed save never authorizes more work.
                try await previousHistoryDelivery?.value
                guard let self, await self.mayDispatchTool(run: run, call: call) else {
                    if toolName == "runCommand" { run.commands?.handlerJoined(token: commandToken) }
                    return
                }
                try await run.binding?.chatHistoryBridge?.begin(call)
                guard await self.mayDispatchTool(run: run, call: call) else {
                    if toolName == "runCommand" { run.commands?.handlerJoined(token: commandToken) }
                    return
                }
            } catch {
                if toolName == "runCommand" { run.commands?.handlerJoined(token: commandToken) }
                await self?.toolHistoryAdmissionFailed(run: run)
                return
            }
            let result = await handler(call, context)
            if toolName == "runCommand" { run.commands?.handlerJoined(token: commandToken) }
            await self?.completeToolCall(
                run: run,
                call: call,
                commandToken: toolName == "runCommand" ? commandToken : nil,
                result: result
            )
        }
        if let task = run.pendingToolTask { run.ownedTasks.append(task) }
    }

    private func mayDispatchTool(run: Run, call: NativeWorkspaceToolCall) -> Bool {
        guard active === run, !run.terminal, !run.cancellation.isCancelled,
              run.pendingToolCall?.callID == call.callID else { return false }
        return true
    }

    private func toolHistoryAdmissionFailed(run: Run) {
        guard active === run, !run.terminal else { return }
        finish(run, error: run.cancellation.isCancelled ? .cancelled : NativeChatToolHistoryCapture.storageFailure)
    }

    private func completeToolCall(
        run: Run,
        call: NativeWorkspaceToolCall,
        commandToken: UUID?,
        result: NativeWorkspaceToolResult
    ) async {
        guard active === run, !run.terminal,
              run.pendingToolCall?.callID == call.callID else {
            await persistLateToolResult(run: run, call: call, commandToken: commandToken, result: result)
            return
        }
        guard !run.cancellation.isCancelled else {
            // Cancellation can become visible before `retire` removes the run
            // from `active`. Preserve the same validated factual outcome as a
            // handler that finishes after retirement, then revoke publication.
            await persistLateToolResult(run: run, call: call, commandToken: commandToken, result: result)
            finish(run, error: .cancelled)
            return
        }
        guard run.approvalPhase != .waiting, run.executionPhase != .running else {
            finish(run, error: .unexpectedEvent("tool-result-during-native-wait"))
            return
        }
        if call.toolName == "runCommand", run.commands?.state == .ownershipUnknown {
            finish(run, error: .unsafeCapabilities); return
        }
        guard result.output.utf8.count <= NativeWorkspaceToolLimits.maximumResultBytes else {
            finish(run, error: .outputTooLarge)
            return
        }
        guard !result.output.contains("\0") else {
            finish(run, error: .malformedResponse)
            return
        }
        do {
            let bytes = result.output.utf8.count
            let commandExecuted = commandWasExecuted(run: run, token: commandToken, call: call)
            guard call.toolName != "runCommand" || !result.success || commandExecuted || result.nativeRemovalPath != nil else { throw NativeRuntimeError.unsafeCapabilities }
            try result.validateResult(for: call, commandExecuted: commandExecuted)
            let readBytes: Int
            do { readBytes = try result.readContextBytes(for: call) }
            catch { throw NativeRuntimeError.malformedResponse }
            guard run.toolResultBytes + bytes <= NativeWorkspaceToolLimits.maximumResultBytesPerTurn,
                  run.readContextBytes + readBytes <= NativeWorkspaceToolLimits.maximumReadContextBytes else { throw NativeRuntimeError.outputTooLarge }
            let payload = try NativeRuntimeWireCodec.toolResult(
                requestID: run.request.requestID, call: call, result: result
            )
            let bridge = run.binding?.publicationBridge
            let reference = try await bridge?.commit(call, result, commandExecuted)
            let history = run.binding?.chatHistoryBridge
            try await history?.commit(call, result, commandExecuted)

            // `commit` is intentionally awaited. A stopped/revoked run cannot
            // use a durable receipt to authorize a later continuation, so it is
            // recorded as non-delivered before retiring this invocation.
            guard active === run, !run.terminal,
                  run.pendingToolCall?.callID == call.callID, !run.cancellation.isCancelled else {
                if let bridge, let reference {
                    try? await bridge.resolve(reference, .notDeliveredAfterRevocation)
                }
                try? await history?.resolve(call.callID, .notDelivered)
                finish(run, error: .cancelled)
                return
            }
            let authenticatedFrame: AuthenticatedFrame
            do {
                authenticatedFrame = try prepareAuthenticatedFrame(
                    payload,
                    run: run,
                    publicationFence: result.publicationFence,
                    publicationGrantID: call.grantID,
                    allowExpandedWorkspaceContinuation: true
                )
            } catch let error as NativeRuntimeError where error == .cancelled {
                if let bridge, let reference {
                    try? await bridge.resolve(reference, .notDeliveredAfterRevocation)
                }
                try? await history?.resolve(call.callID, .notDelivered)
                throw error
            } catch {
                // Authentication and frame construction are pre-write. Only a
                // rejected publication fence proves non-delivery; every other
                // failure stays conservative for a future bridge backend.
                if let bridge, let reference {
                    try? await bridge.resolve(reference, .deliveryUncertain)
                }
                try? await history?.resolve(call.callID, .uncertain)
                throw error
            }
            do {
                try writeAuthenticatedFrame(authenticatedFrame, run: run)
            } catch {
                // Pipe cancellation can follow partial byte progress. This
                // path must never mark a receipt as definitely not delivered.
                if let bridge, let reference {
                    try? await bridge.resolve(reference, .deliveryUncertain)
                }
                try? await history?.resolve(call.callID, .uncertain)
                throw error
            }
            // Capture the settlement task before admitting the next call. The
            // next handler awaits this same task even if the child is faster
            // than the durable writer. Pending delivery remains unknown if a
            // crash or revoked owner prevents the final record.
            let deliveryTask: Task<Void, Error>?
            if let history {
                deliveryTask = Task { try await history.resolve(call.callID, .delivered) }
                run.historyDelivery = deliveryTask
            } else { deliveryTask = nil }
            // The pipe write is complete. Clear the consumed call before the
            // next suspension: the child may immediately emit its next tool
            // call, which must not be rejected as an overlapping invocation.
            run.toolResultBytes += bytes
            run.readContextBytes += readBytes
            run.pendingToolCall = nil
            run.pendingCommandToken = nil
            run.pendingToolTask = nil
            guard generationProgress(run) else { return }
            try await deliveryTask?.value
            if history != nil { yield(.toolReceiptDelivered, run: run) }
            if let bridge, let reference {
                try await bridge.resolve(reference, .delivered)
                // The receipt is now a durable delivered fact. Notify only the
                // Local Worker observer so its queue can refresh evidence; no
                // untrusted path, arguments, output, or result bytes cross this
                // presentation event.
                yield(.toolReceiptDelivered, run: run)
            }
        } catch let error as NativeRuntimeError {
            finish(run, error: error)
        } catch {
            finish(run, error: .writeFailed)
        }
    }

    /// A handler may return after Stop has revoked its publication fence and
    /// retired the runtime. A Local Worker may retain the validated outcome
    /// while cancelling. Ordinary-chat storage can refuse a revoked owner; its
    /// requested record then truthfully retains an unknown outcome. Neither
    /// route reopens or publishes the continuation.
    private func persistLateToolResult(
        run: Run,
        call: NativeWorkspaceToolCall,
        commandToken: UUID?,
        result: NativeWorkspaceToolResult
    ) async {
        let bridge = run.binding?.publicationBridge
        let history = run.binding?.chatHistoryBridge
        guard bridge != nil || history != nil,
              result.output.utf8.count <= NativeWorkspaceToolLimits.maximumResultBytes,
              !result.output.contains("\0") else { return }
        let commandExecuted = commandWasExecuted(run: run, token: commandToken, call: call)
        do {
            guard call.toolName != "runCommand" || !result.success || commandExecuted || result.nativeRemovalPath != nil else { return }
            try result.validateResult(for: call, commandExecuted: commandExecuted)
            if let bridge {
                let reference = try await bridge.commit(call, result, commandExecuted)
                try await bridge.resolve(reference, .notDeliveredAfterRevocation)
            }
            try await history?.commit(call, result, commandExecuted)
            try await history?.resolve(call.callID, .notDelivered)
        } catch {
            // The retained Local Worker owner reports an unresolved bridge
            // failure during task settlement. A retired runtime cannot send or
            // restart this continuation.
        }
    }

    private func commandWasExecuted(
        run: Run,
        token: UUID?,
        call: NativeWorkspaceToolCall
    ) -> Bool {
        guard call.toolName == "runCommand" else { return false }
        return run.executionPhase == .finished ||
            (token.map { run.commands?.didBeginExecution(token: $0) == true } ?? false)
    }

    private struct AuthenticatedFrame {
        let bytes: Data
        let sequence: Int
    }

    private func sendAuthenticated(
        _ payload: Data,
        run: Run,
        publicationFence: NativeWorkspacePublicationFence? = nil,
        publicationGrantID: String? = nil,
        isCancellationFrame: Bool = false,
        browserPermit: NativeBrowserPublicationPermit? = nil,
        allowExpandedFrame: Bool = false
    ) throws {
        let authenticated = try prepareAuthenticatedFrame(
            payload,
            run: run,
            publicationFence: publicationFence,
            publicationGrantID: publicationGrantID,
            browserPermit: browserPermit,
            allowExpandedFrame: allowExpandedFrame
        )
        try writeAuthenticatedFrame(authenticated, run: run, isCancellationFrame: isCancellationFrame)
    }

    /// Build and authorize a frame without entering pipe I/O. This lets the
    /// Local Worker bridge distinguish a fence denial from a possibly partial
    /// physical write, while ordinary chat retains its existing send API.
    private func prepareAuthenticatedFrame(
        _ payload: Data,
        run: Run,
        publicationFence: NativeWorkspacePublicationFence? = nil,
        publicationGrantID: String? = nil,
        browserPermit: NativeBrowserPublicationPermit? = nil,
        allowExpandedFrame: Bool = false,
        allowExpandedWorkspaceContinuation: Bool = false,
        isSkillResult: Bool = false
    ) throws -> AuthenticatedFrame {
        guard let sessionKey = run.sessionKey, let sessionID = run.sessionID else {
            throw NativeRuntimeError.authenticationFailed
        }
        let sequence = run.requestSequence + 1
        let frame = try NativeRuntimeWireCodec.authenticatedRequest(
            payload: payload,
            sessionKey: sessionKey,
            sessionID: sessionID,
            sequence: sequence
        )
        // The runtime accepts a result for an admitted skill up to its
        // response-frame limit. The generate and MCP request limits stay smaller.
        let generalLimit = browserPermit != nil || isSkillResult
            ? NativeRuntimeProtocolV3.maximumGeneralResponseFrameBytes : NativeRuntimeProtocolV3.maximumGeneralRequestFrameBytes
        guard (browserPermit == nil && (allowExpandedFrame || allowExpandedWorkspaceContinuation))
            || frame.count <= generalLimit + 1 else { throw NativeRuntimeError.frameTooLarge }
        // This synchronous authorization is the publication linearization
        // point. It runs after frame construction and immediately before the
        // physical write, with no actor hop and no lock held during I/O.
        if let publicationGrantID {
            guard let publicationFence,
                  publicationFence.authorize(grantID: publicationGrantID) else {
                throw NativeRuntimeError.cancelled
            }
        } else if publicationFence != nil {
            throw NativeRuntimeError.cancelled
        }
        if let browserPermit, !browserPermit.authorize() { throw NativeRuntimeError.cancelled }
        return .init(bytes: frame, sequence: sequence)
    }

    private func writeAuthenticatedFrame(
        _ authenticated: AuthenticatedFrame,
        run: Run,
        isCancellationFrame: Bool = false
    ) throws {
        do { try run.io.write(authenticated.bytes, isCancelled: { !isCancellationFrame && run.cancellation.isCancelled }) }
        // Preserve the write's actual cancellation result. Reading the token
        // here instead would hide an independent I/O failure that happened first.
        catch let error as NativeRuntimeError where error == .cancelled { throw error }
        catch { throw NativeRuntimeError.writeFailed }
        run.requestSequence = authenticated.sequence
    }

    private func spawn(
        location: NativeRuntimeExecutableLocation,
        bootstrapSecret: Data,
        input: Pipe,
        output: Pipe,
        descriptors: NativeRuntimeSpawnDescriptorOwner
    ) throws -> (child: NativeRuntimeChildProcess, pipeEndsClosed: Bool) {
        defer { descriptors.closeAll() }
        var actions: posix_spawn_file_actions_t? = nil
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw NativeRuntimeError.launchFailed
        }
        defer { posix_spawn_file_actions_destroy(&actions) }

        var attributes: posix_spawnattr_t? = nil
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw NativeRuntimeError.launchFailed
        }
        defer { posix_spawnattr_destroy(&attributes) }
        // Swift executor threads may block termination signals. Child runtime
        // handlers need an explicit signal baseline, independent of that thread.
        var empty = sigset_t(), defaults = sigset_t()
        sigemptyset(&empty); sigfillset(&defaults)
        guard posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        ) == 0,
              posix_spawnattr_setsigmask(&attributes, &empty) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaults) == 0 else {
            throw NativeRuntimeError.launchFailed
        }

        let inputRead = input.fileHandleForReading.fileDescriptor
        let outputWrite = output.fileHandleForWriting.fileDescriptor
        let childInput = Darwin.fcntl(inputRead, F_DUPFD_CLOEXEC, 3)
        guard childInput >= 3 else { throw NativeRuntimeError.launchFailed }
        descriptors.adopt(childInput)
        let childOutput = Darwin.fcntl(outputWrite, F_DUPFD_CLOEXEC, 3)
        guard childOutput >= 3 else { throw NativeRuntimeError.launchFailed }
        descriptors.adopt(childOutput)

        guard posix_spawn_file_actions_adddup2(&actions, childInput, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, childOutput, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, childInput) == 0,
              posix_spawn_file_actions_addclose(&actions, childOutput) == 0 else {
            throw NativeRuntimeError.launchFailed
        }
        let stderrResult = "/dev/null".withCString {
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, $0, O_WRONLY, 0)
        }
        guard stderrResult == 0 else { throw NativeRuntimeError.launchFailed }
        if let currentDirectory = location.currentDirectoryURL {
            let result = currentDirectory.path.withCString {
                posix_spawn_file_actions_addchdir_np(&actions, $0)
            }
            if result != 0 { throw NativeRuntimeError.launchFailed }
        }

        var argumentPointers: [UnsafeMutablePointer<CChar>?] = []
        defer { argumentPointers.compactMap { $0 }.forEach { Darwin.free($0) } }
        for argument in [location.executableURL.path] + location.arguments {
            guard let pointer = Darwin.strdup(argument) else { throw NativeRuntimeError.launchFailed }
            argumentPointers.append(pointer)
        }
        argumentPointers.append(nil)

        // The Swift String and Data copies are cleared/deallocated on a
        // best-effort basis only. The mutable C environment buffer is always
        // overwritten before it is freed, immediately after posix_spawn.
        let bootstrapValue = NativeRuntimeWireCodec.base64URL(bootstrapSecret)
        let assignment = "\(NativeRuntimeProtocolV1.bootstrapSecretEnvironment)=\(bootstrapValue)"
        guard let environmentPointer = Darwin.strdup(assignment) else {
            throw NativeRuntimeError.launchFailed
        }
        defer {
            Darwin.memset(environmentPointer, 0, Darwin.strlen(environmentPointer))
            Darwin.free(environmentPointer)
        }
        let bundledResources = Bundle.main.resourceURL?.standardizedFileURL
        var gatewayReaderPointer: UnsafeMutablePointer<CChar>?
        if Bundle.main.bundleURL.pathExtension == "app",
           let bundledResources, bundledResources == location.currentDirectoryURL,
           let executable = Bundle.main.executableURL?.standardizedFileURL {
            guard let pointer = Darwin.strdup("FUSION_NATIVE_GATEWAY_READER=\(executable.path)") else {
                throw NativeRuntimeError.launchFailed
            }
            gatewayReaderPointer = pointer
        }
        defer { if let gatewayReaderPointer { Darwin.free(gatewayReaderPointer) } }
        var environmentPointers: [UnsafeMutablePointer<CChar>?] = [environmentPointer]
        if let gatewayReaderPointer { environmentPointers.append(gatewayReaderPointer) }
        environmentPointers.append(nil)
        var processIdentifier: pid_t = 0
        let result = location.executableURL.path.withCString { executablePath in
            argumentPointers.withUnsafeMutableBufferPointer { arguments in
                environmentPointers.withUnsafeMutableBufferPointer { environment in
                    posix_spawn(
                        &processIdentifier,
                        executablePath,
                        &actions,
                        &attributes,
                        arguments.baseAddress!,
                        environment.baseAddress!
                    )
                }
            }
        }
        guard result == 0, processIdentifier > 0 else { throw NativeRuntimeError.launchFailed }

        let child = NativeRuntimeChildProcess(processIdentifier: processIdentifier)
        var closed = true
        do { try input.fileHandleForReading.close() } catch { closed = false }
        do { try output.fileHandleForWriting.close() } catch { closed = false }
        return (child, closed)
    }

    private func addOutput(_ text: String, run: Run, isReasoning: Bool = false) -> Bool {
        run.outputBytes += text.utf8.count
        let limit = run.request.fileAssistance == nil ? run.request.maximumResponseTextBytes : NativeRuntimeProtocolV2.maximumFileTextBytes
        guard run.outputBytes <= limit else {
            finish(run, error: NativeRuntimeError.outputTooLarge)
            return false
        }
        if !isReasoning { run.accumulatedText += text }
        return true
    }

    private func yield(_ event: NativeRuntimeEvent, run: Run) {
        switch run.continuation.yield(event) {
        case .enqueued: break
        case .dropped(let dropped):
            // Answer deltas have a terminal copy. Separate reasoning does not;
            // refuse completion if its bounded delivery loses a chunk.
            if case .reasoningDelta = dropped {
                finish(run, error: NativeRuntimeEventRelay.overflow)
            }
        case .terminated:
            finish(run, error: NativeRuntimeError.cancelled)
        @unknown default:
            finish(run, error: NativeRuntimeError.cancelled)
        }
    }

    private func finish(_ run: Run, terminal: NativeRuntimeEvent) {
        guard active === run, !run.terminal else { return }
        if let delivery = run.historyDelivery {
            // Do not revoke the writer owner merely because the runtime emits
            // its final answer immediately after receiving the tool result.
            run.awaitingHistoryTerminal = true
            let task = Task { [weak self] in
                do {
                    try await delivery.value
                    await self?.publishTerminal(run, terminal: terminal)
                } catch {
                    await self?.toolHistoryAdmissionFailed(run: run)
                }
            }
            run.ownedTasks.append(task)
            return
        }
        publishTerminal(run, terminal: terminal)
    }

    private func publishTerminal(_ run: Run, terminal: NativeRuntimeEvent) {
        guard active === run, !run.terminal else { return }
        if let binding = run.request.memoryBinding, !binding.grantPublication.isCurrent {
            finish(run, error: .cancelled)
            return
        }
        guard !run.cancellation.isCancelled else { finish(run, error: .cancelled); return }
        run.terminal = true
        run.contextAccounting.freeze()
        if let reportedModelID = run.reportedModelID {
            _ = run.continuation.yield(.answeringModel(reportedModelID))
        }
        _ = run.continuation.yield(terminal)
        run.continuation.finish()
        retire(run)
    }

    private func finish(_ run: Run, error: NativeRuntimeError) {
        guard active === run, !run.terminal else { return }
        run.terminal = true
        run.contextAccounting.freeze()
        run.continuation.finish(throwing: error)
        retire(run)
    }

    private func armTimeout(_ run: Run, duration: Duration) {
        run.timeoutTask?.cancel()
        let epoch = UUID()
        run.timerEpoch = epoch
        run.timeoutDeadline = .now + max(.zero, duration)
        run.timeoutTask = Task { [weak self, weak run] in
            var delay = max(.zero, duration)
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) }
                catch { return }
                guard let run, let remaining = await self?.timeout(run: run, epoch: epoch) else { return }
                delay = remaining
            }
        }
        if let task = run.timeoutTask { run.ownedTasks.append(task) }
    }

    private func setExecution(started: Bool, run: Run, call: NativeWorkspaceToolCall) throws {
        guard active === run, !run.terminal, !run.cancellation.isCancelled,
              run.pendingToolCall == call else { throw NativeRuntimeError.cancelled }
        guard call.toolName == "runCommand", run.approvalPhase == .resumed,
              started ? run.executionPhase == .unused : run.executionPhase == .running else {
            finish(run, error: .unsafeCapabilities)
            throw NativeRuntimeError.unsafeCapabilities
        }
        if started {
            run.remainingGeneration -= run.generationStartedAt.duration(to: .now)
            guard run.remainingGeneration > .zero else {
                finish(run, error: .timedOut)
                throw NativeRuntimeError.timedOut
            }
            run.executionPhase = .running
            run.executionStartedAt = .now
            armTimeout(run, duration: NativeRuntimeProtocolV3.maximumExecutionWait)
        } else {
            guard let began = run.executionStartedAt,
                  began.duration(to: .now) < NativeRuntimeProtocolV3.maximumExecutionWait else {
                finish(run, error: .timedOut)
                throw NativeRuntimeError.timedOut
            }
            run.executionPhase = .finished
            run.generationStartedAt = .now
            if run.request.usesGenerationIdleTimeout { run.remainingGeneration = run.request.timeout }
            armTimeout(run, duration: run.remainingGeneration)
        }
        do {
            try sendAuthenticated(NativeRuntimeWireCodec.toolExecution(
                requestID: run.request.requestID, call: call, started: started
            ), run: run)
        } catch let error as NativeRuntimeError where error == .cancelled {
            finish(run, error: error)
            throw error
        } catch {
            finish(run, error: .writeFailed)
            throw NativeRuntimeError.writeFailed
        }
        if started {
            guard let commands = run.commands, let token = run.pendingCommandToken else {
                finish(run, error: .unsafeCapabilities); throw NativeRuntimeError.unsafeCapabilities
            }
            do { try commands.beganExecution(token: token) }
            catch { finish(run, error: .unsafeCapabilities); throw NativeRuntimeError.unsafeCapabilities }
        }
    }

    private func setApproval(waiting: Bool, run: Run, call: NativeWorkspaceToolCall) throws {
        guard active === run, !run.terminal, !run.cancellation.isCancelled,
              run.pendingToolCall == call else { throw NativeRuntimeError.cancelled }
        guard NativeWorkspaceToolLimits.approvalToolNames.contains(call.toolName),
              waiting ? run.approvalPhase == .unused : run.approvalPhase == .waiting else {
            finish(run, error: .unsafeCapabilities)
            throw NativeRuntimeError.unsafeCapabilities
        }
        if waiting {
            run.remainingGeneration -= run.generationStartedAt.duration(to: .now)
            guard run.remainingGeneration > .zero else {
                finish(run, error: .timedOut)
                throw NativeRuntimeError.timedOut
            }
            run.approvalPhase = .waiting
            run.approvalStartedAt = .now
            armTimeout(run, duration: NativeRuntimeProtocolV3.maximumApprovalWait)
        } else {
            guard let started = run.approvalStartedAt,
                  started.duration(to: .now) < NativeRuntimeProtocolV3.maximumApprovalWait else {
                finish(run, error: .timedOut)
                throw NativeRuntimeError.timedOut
            }
            run.approvalPhase = .resumed
            run.generationStartedAt = .now
            if run.request.usesGenerationIdleTimeout { run.remainingGeneration = run.request.timeout }
            armTimeout(run, duration: run.remainingGeneration)
        }
        do {
            try sendAuthenticated(NativeRuntimeWireCodec.toolApproval(
                requestID: run.request.requestID, call: call, waiting: waiting
            ), run: run)
        } catch let error as NativeRuntimeError where error == .cancelled {
            finish(run, error: error)
            throw error
        } catch {
            finish(run, error: .writeFailed)
            throw NativeRuntimeError.writeFailed
        }
    }

    /// Progress never replaces approval/execution deadlines or creates per-token tasks.
    @discardableResult
    private func generationProgress(_ run: Run) -> Bool {
        guard active === run, !run.terminal else { return false }
        guard run.request.usesGenerationIdleTimeout,
              run.approvalPhase != .waiting, run.executionPhase != .running else { return true }
        let now = ContinuousClock.now
        guard now < run.timeoutDeadline else {
            finish(run, error: .timedOut); return false
        }
        run.remainingGeneration = run.request.timeout
        run.generationStartedAt = now
        run.timeoutDeadline = now + run.request.timeout
        return true
    }

    private func timeout(run: Run, epoch: UUID) -> Duration? {
        guard active === run, !run.terminal, run.timerEpoch == epoch else { return nil }
        let remaining = ContinuousClock.now.duration(to: run.timeoutDeadline)
        if remaining > .zero { return remaining }
        finish(run, error: NativeRuntimeError.timedOut)
        return nil
    }

    private func outputEnded(run: Run) {
        guard active === run, !run.terminal else { return }
        for event in run.decoder.finish() {
            switch event {
            case .oversizedFrame: finish(run, error: NativeRuntimeError.frameTooLarge)
            case .line(let line): handle(line, run: run)
            }
            if run.terminal { return }
        }
        run.outputReachedEOF = true
        finishAfterChildAndOutput(run)
    }

    private func readFailed(run: Run, error: Error) {
        guard active === run, !run.terminal else { return }
        finish(run, error: (error as? NativeRuntimeError) ?? .malformedResponse)
    }

    private func childExited(run: Run, observation: NativeRuntimeChildExitObservation) {
        guard active === run, !run.terminal else { return }
        guard observation != .running else { return }
        run.childExitObservation = observation
        if case .ownershipUnknown = observation {
            // An unknown owner cannot supply a trustworthy normal-exit signal.
            logUnexpectedChildExit(status: -1, ownershipKnown: false, run: run)
            finish(run, error: NativeRuntimeError.childExited(-1))
        } else {
            finishAfterChildAndOutput(run)
        }
    }

    private func finishAfterChildAndOutput(_ run: Run) {
        guard active === run, !run.terminal, !run.awaitingHistoryTerminal, run.outputReachedEOF,
              let status = run.childExitObservation?.exitCode else { return }
        // Reaping can precede consumption of the child's final buffered frame.
        // Let the reader publish that frame before projecting an exit failure.
        // A retained pipe writer still remains bounded by cancellation/timeout.
        logUnexpectedChildExit(status: status, ownershipKnown: true, run: run)
        finish(run, error: NativeRuntimeError.childExited(status))
    }

    /// A child exit without an authenticated terminal frame is a runtime
    /// lifecycle boundary, not a provider diagnostic. Keep this single log
    /// line to fixed, non-user-derived scalars so it can help distinguish exit
    /// classes without retaining model output, request metadata, or secrets.
    private func logUnexpectedChildExit(status: Int32, ownershipKnown: Bool, run: Run) {
        let contextSettled = run.contextAccounting.snapshot.hasConfirmedSettlement
        Self.lifecycleLogger.error(
            "native child exit status=\(status, privacy: .public) ownershipKnown=\(ownershipKnown, privacy: .public) accepted=\(run.accepted, privacy: .public) contextSettled=\(contextSettled, privacy: .public) outputEOF=\(run.outputReachedEOF, privacy: .public) responseSequence=\(run.responseSequence, privacy: .public)"
        )
    }

    private func retire(_ run: Run) {
        guard active === run else { return }
        active = nil
        run.admission.close()
        run.binding?.publicationFence.revoke()
        run.request.browserBinding?.cancel()
        run.request.memoryBinding?.cancel()
        run.pendingBrowserTask?.cancel()
        run.pendingMemoryTask?.cancel()
        run.pendingExtensionTask?.cancel()
        run.pendingExtensionTask = nil
        run.pendingExtensionCall = nil
        run.pendingBrowserTask = nil
        run.pendingBrowserCall = nil
        run.pendingMemoryTask = nil
        run.pendingMemoryCall = nil
        eraseSecrets(run)
        run.timeoutTask?.cancel()
        run.pendingToolTask?.cancel()
        run.commands?.cancelNative()
        run.pendingToolTask = nil
        run.pendingToolCall = nil
        run.pendingCommandToken = nil
        run.io.closeWrite()
        if run.outputTask == nil { run.io.closeReadAfterReaderExit() }
        if let child = run.child {
            child.send(SIGTERM)
            let escalation = Task.detached {
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { return }
                child.send(SIGKILL)
            }
            run.ownedTasks.append(escalation)
        } else { close(run) }
        run.outputTask?.cancel()
        // All callback tasks are attached before the actor can retire this run.
        // The independently retained owner joins them outside the actor/callback,
        // including handlers whose current pending pointer was already cleared.
        run.admission.cleanupOwner.begin(tasks: run.ownedTasks) { [run] in
            run.commands?.closeRegistrationAfterHandlerJoin()
            let commands = run.commands?.state ?? .settled
            let pipes = run.io.cleanupState
            if commands == .ownershipUnknown || pipes == .ownershipUnknown || run.spawnDescriptors.state == .ownershipUnknown || !run.childEndsClosed {
                return .ownershipUnknown
            }
            if let child = run.child {
                switch child.exitObservation {
                case .ownershipUnknown: return .ownershipUnknown
                case .running: return .pending
                case .exited, .signalled: break
                }
            }
            return commands == .settled && pipes == .settled ? .settled : .pending
        }
    }

    private func close(_ run: Run) {
        eraseSecrets(run)
        if !run.childEndsAttempted {
            run.childEndsAttempted = true
            var closed = true
            do { try run.input.fileHandleForReading.close() } catch { closed = false }
            do { try run.output.fileHandleForWriting.close() } catch { closed = false }
            run.childEndsClosed = closed
        }
        run.io.closeWrite()
        if run.outputTask == nil { run.io.closeReadAfterReaderExit() }
    }

    private func eraseBootstrapSecret(_ run: Run) {
        if let count = run.bootstrapSecret?.count {
            run.bootstrapSecret?.resetBytes(in: 0..<count)
        }
        run.bootstrapSecret = nil
    }

    private func eraseSecrets(_ run: Run) {
        eraseBootstrapSecret(run)
        if let count = run.sessionKey?.count {
            run.sessionKey?.resetBytes(in: 0..<count)
        }
        run.sessionKey = nil
        run.sessionID = nil
    }
}
