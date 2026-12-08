import Foundation
import Darwin

/// Pinned transport with separate account-only and scoped text-only admission.
/// Built-in/dynamic requests never grant authority.
actor NativeCodexAppServerClient {
    private var child: NativeCodexChildProcess?
    private var reader: Task<Void, Never>?
    private let connection = NativeCodexConnectionOwnership()
    private var connectionResources: NativeCodexChildResources?
    private var connectionRoots: [NativeCodexConnectionTaskRole: Task<Void, Never>] = [:]
    private var connectionRegistrationClosed = false
    private var retirement: Task<Void, Never>?
    private var cleanupOwner: NativeRuntimeCleanupOwner?
    private var processWaitOwner: NativeRuntimeCleanupOwner?
    private let connectionTaskDidReturnBody: @Sendable (NativeCodexConnectionTaskRole) async -> Void
    var cleanupState: NativeRuntimeCleanupState {
        cleanupOwner?.state ?? (terminal && child == nil ? .settled : .pending)
    }
    var cleanupIncomplete: Bool { terminal && cleanupState != .settled }
    var isStopped: Bool { terminal && textRun == nil && cleanupState == .settled }
    var readDisposition: NativeCodexConnectionReadDisposition { connection.readDisposition }
    private var decoder = NativeCodexLineDecoder()
    private var outputBytes = 0
    private var sequence = 0
    private var serverRequestCount = 0
    private var serverIDs: [NativeCodexProtocol.ID] = []
    private var pending: (id: Int, request: NativeCodexProtocol.Request, continuation: CheckedContinuation<Data, Error>)?
    private var deadlineTask: Task<Void, Never>?
    private var initialized = false
    private var readyForRequests = false
    private let accountStream: AsyncStream<NativeCodexAccountEvent>
    private let accountContinuation: AsyncStream<NativeCodexAccountEvent>.Continuation
    private var terminal = false
    private let allowAccountOperations: Bool
    private var textSession: NativeCodexTextSession?
    private var textDispatchEvidence: NativeSubscriptionDispatchRecord?
    private var launchedDirectory: String?
    private var launchedModelProvider: String?
    private var scopedAccountReady = false
    private var awaitingEphemeralLoginCompletion = false
    private var pendingChatGPTCredential: NativeChatGPTLaunchCredential?
#if DEBUG && !FUSION_RELEASE_BUILD
    private var fixtureAttestation: (@Sendable () throws -> Void)?
    private var fixtureImageAdmission: NativeCodexChildProcess.ImageAdmission?
    func installSyntheticImageAdmission(_ check: @escaping NativeCodexChildProcess.ImageAdmission) {
        precondition(child == nil && !terminal)
        fixtureImageAdmission = check
    }

    func installSyntheticRunningAttestation(_ check: @escaping @Sendable () throws -> Void) {
        precondition(child == nil && !terminal)
        fixtureAttestation = check
    }
#endif
    private var textContinuation: AsyncThrowingStream<NativeCodexTextEvent, Error>.Continuation?
    private var textRun: NativeCodexTextTaskOwnership?
    // The account may still be joining its forwarder after native publication.
    // A connection failure must seal that same handoff before listener dispatch.
    private weak var accountTextAdmission: NativeCodexAccountTextAdmission?
    private var textRoots: [NativeCodexTextTaskRole: Task<Void, Never>] = [:]
    private var textRegistrationClosed = false
    private var textJoin: Task<Void, Never>?
    private let textTaskDidReturnBody: @Sendable (NativeCodexTextTaskRole) async -> Void
    private let allowTextOperations: Bool
    private var notificationCount = 0
    private(set) var receivedNotificationMethods: [String] = []
    /// Payload-free observation for pinned compatibility fixtures; not authority.
    private(set) var discardedTextWarningCount = 0

    init(allowAccountOperations: Bool = false, allowTextOperations: Bool = false,
         textTaskDidReturnBody: @escaping @Sendable (NativeCodexTextTaskRole) async -> Void = { _ in },
         connectionTaskDidReturnBody: @escaping @Sendable (NativeCodexConnectionTaskRole) async -> Void = { _ in }) {
        self.connectionTaskDidReturnBody = connectionTaskDidReturnBody
        self.textTaskDidReturnBody = textTaskDidReturnBody
        self.allowTextOperations = allowTextOperations
        self.allowAccountOperations = allowAccountOperations
        let pair = AsyncStream<NativeCodexAccountEvent>.makeStream(bufferingPolicy: .bufferingOldest(16))
        accountStream = pair.stream; accountContinuation = pair.continuation
    }
    deinit {
        connection.cancel(); deadlineTask?.cancel(); textRun?.sealFailure()
        for task in textRoots.values { task.cancel() }
        textContinuation?.finish(); accountContinuation.finish()
        // Failure observers self-retain independently. If no observer exists,
        // destruction captures every original root without awaiting from one.
        if cleanupOwner == nil, let process = child {
            connection.endReading(.abandoned)
            process.stop()
            let roots = Array(connectionRoots.values) + Array(textRoots.values)
            let step = Task.detached { await process.retireWithoutReaper() }
            let processWait = NativeRuntimeCleanupOwner()
            processWait.begin(tasks: [step], finalObservation: { process.processWaitCleanupState })
            let joined = Task.detached {
                for root in roots { await root.value }
                process.closePipesAfterIOJoined()
                await step.value
            }
            let owner = NativeRuntimeCleanupOwner()
            owner.begin(tasks: [joined], finalObservation: { process.physicalCleanupState })
        }
    }
    func accountEvents() -> AsyncStream<NativeCodexAccountEvent> { accountStream }

    nonisolated func cancelAdmission() { connection.cancel() }

    /// Starts no requests. Supplying a version is compatibility selection, not binary attestation.
    func start(executable: URL, arguments: [String], directory: URL, version: String, environment: [String: String] = [:], lifetime: (any Sendable)? = nil, waitForChild: @escaping NativeCodexChildProcess.WaitForChild = { Darwin.waitpid($0, $1, $2) },
               closeSpawnDescriptor: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) },
               chatGPTCredential: NativeChatGPTLaunchCredential? = nil, vendorProgram: NativeVendorProgram? = nil) throws {
        guard NativeVendorPrograms.versionParts(version) != nil else { throw NativeCodexTransportError.unsupportedVersion }
        guard chatGPTCredential == nil || (!allowAccountOperations && vendorProgram != nil) else { throw NativeCodexTransportError.invalidRequest }
        guard child == nil, !terminal else { throw NativeCodexTransportError.busy }
        guard connection.isOpen else { throw NativeCodexTransportError.cancelled }
        let resources = NativeCodexChildResources(lifetime: lifetime, closeSpawnDescriptor: closeSpawnDescriptor)
        connectionResources = resources
        let admitImage: NativeCodexChildProcess.ImageAdmission
#if DEBUG && !FUSION_RELEASE_BUILD
        admitImage = fixtureImageAdmission ?? NativeVendorExec.Image.init(program:vendor:)
#else
        admitImage = NativeVendorExec.Image.init(program:vendor:)
#endif
        let process: NativeCodexChildProcess
        do {
            process = try NativeCodexChildProcess(executable: executable, arguments: arguments,
                directory: directory, environment: environment, lifetime: lifetime, waitForChild: waitForChild,
                closeSpawnDescriptor: closeSpawnDescriptor, resources: resources, vendorProgram: vendorProgram,
                imageAdmission: admitImage,
                admitSpawn: { [connection] in
                    guard connection.claimWrite() else { throw NativeCodexTransportError.cancelled }
                })
        } catch {
            terminal = true; connectionRegistrationClosed = true; connection.seal(.launchFailed)
            accountContinuation.finish(); resources.closeUnspawned()
            let owner = NativeRuntimeCleanupOwner(); cleanupOwner = owner
            owner.begin(tasks: [], finalObservation: { resources.cleanupState })
            throw error
        }
        child = process
#if DEBUG && !FUSION_RELEASE_BUILD
        if let fixtureAttestation { process.installSyntheticRunningAttestation(fixtureAttestation) }
#endif
        launchedDirectory = directory.path
        launchedModelProvider = chatGPTCredential == nil ? nil : "openai_chatgpt_plan"
        pendingChatGPTCredential = chatGPTCredential
        let connection = connection
        installConnectionTask(.controller) { [weak self] in
            for await error in connection.signals {
                await self?.fail(error, from: process)
                break
            }
        }
        reader = installConnectionTask(.reader) { [weak self] in
            do {
                while let bytes = try await Task.detached(operation: { try process.readChunk() }).value {
                    guard await self?.consume(bytes, from: process) == true else { return }
                }
                await self?.ended(process)
            } catch { await self?.fail(.childExited, from: process) }
        }
    }
    @discardableResult
    private func installConnectionTask(_ role: NativeCodexConnectionTaskRole,
                                       operation: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
        guard !connectionRegistrationClosed, connectionRoots[role] == nil else { return nil }
        let hook = connectionTaskDidReturnBody
        let task = Task { await operation(); await hook(role) }
        connectionRoots[role] = task
        return task
    }
    private func writeConnection(_ frame: Data, role: NativeCodexConnectionTaskRole,
                                 from process: NativeCodexChildProcess) async throws {
        guard child === process, !terminal, connection.isOpen, !connectionRegistrationClosed,
              connectionRoots[role] == nil else { throw NativeCodexTransportError.cancelled }
        let connection = connection, hook = connectionTaskDidReturnBody
        let writer = Task { () -> Result<Void, Error> in
            let result: Result<Void, Error>
            do {
                try await Task.detached {
                    guard connection.claimWrite() else { throw NativeCodexTransportError.cancelled }
                    try process.write(frame)
                }.value
                result = .success(())
            } catch { result = .failure(error) }
            await hook(role)
            return result
        }
        // This retained outer root joins the physical writer and its return hook.
        connectionRoots[role] = Task { _ = await writer.value }
        try await writer.value.get()
    }

    func request(_ request: NativeCodexProtocol.Request, timeout: Duration = .seconds(10)) async throws -> Data {
        try await self.request(request, timeout: timeout, textRun: nil)
    }

    private func request(_ request: NativeCodexProtocol.Request, timeout: Duration = .seconds(10),
                         textRun run: NativeCodexTextTaskOwnership?, dispatchEvidence: NativeSubscriptionDispatchRecord? = nil) async throws -> Data {
        let stage: NativeCodexTextRPCStage?
        switch request {
        case .textThread: stage = .threadStart
        case .textTurn: stage = .turnStart
        case .unloadTextThread: stage = .unsubscribe
        default: stage = nil
        }
        // A captured run losing admission is cancellation, not a new request
        // for capabilities. Public unscoped text RPCs remain capability-denied.
        if let run {
            guard textRun === run, run.isOpen, !textRegistrationClosed else {
                throw NativeCodexTransportError.cancelled
            }
        }
        if launchedModelProvider != nil && !scopedAccountReady {
            switch request {
            case .initialize, .ephemeralChatGPTBearer: break
            default: throw NativeCodexTransportError.busy
            }
        }
        let scopedTextRequest = allowTextOperations && stage != nil && run != nil
        guard !request.requiresGenerationAdmission || scopedTextRequest || NativeCodexProtocol.generationCapabilityAdmitted else {
            throw NativeCodexTransportError.capabilityNotAdmitted
        }
        guard !request.requiresAccountAdmission || allowAccountOperations else { throw NativeCodexTransportError.accountOperationsDisabled }
        guard let process = child, !terminal else { throw NativeCodexTransportError.notStarted }
        guard connection.isOpen, !connectionRegistrationClosed else { throw NativeCodexTransportError.cancelled }
        guard textRun == nil || scopedTextRequest else { throw NativeCodexTransportError.busy }
        guard pending == nil else { throw NativeCodexTransportError.busy }
        guard sequence < NativeCodexProtocol.maximumRequests else { throw NativeCodexTransportError.sessionExhausted }
        guard timeout > .zero, timeout <= .seconds(120) else {
            throw NativeCodexTransportError.invalidRequest
        }
        if case .initialize = request {
            guard !initialized, sequence == 0 else { throw NativeCodexTransportError.invalidRequest }
        } else { guard readyForRequests else { throw NativeCodexTransportError.invalidRequest } }
        try Task.checkCancellation()
        sequence += 1
        let id = sequence
        if case .ephemeralChatGPTBearer(let credential) = request {
            guard process.vendorWasVerified, pendingChatGPTCredential === credential, !allowAccountOperations else {
                throw NativeCodexTransportError.invalidRequest
            }
            pendingChatGPTCredential = nil
            awaitingEphemeralLoginCompletion = true
        }
        let frame = try request.envelope(id: id)
        dispatchEvidence?.observeCodexFrame(frame)
        let evidenceStage: NativeSubscriptionDispatchRecord.WriteStage?
        switch request { case .textThread: evidenceStage = .model; case .textTurn: evidenceStage = .input; default: evidenceStage = nil }
        let memoryPublication: NativeComposerMemoryPublication?
        if case .textTurn(_, _, _, let input) = request { memoryPublication = input?.publication }
        else { memoryPublication = nil }
        let connection = connection
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                if let run, let stage {
                    guard textRun === run, run.installWrite(id: id), !textRegistrationClosed,
                          textRoots[.writer(stage)] == nil, textRoots[.rpcDeadline(stage)] == nil else {
                        continuation.resume(throwing: NativeCodexTransportError.cancelled); return
                    }
                    pending = (id, request, continuation)
                    installTextTask(.rpcDeadline(stage), run: run) { [weak self] in
                        do { try await Task.sleep(for: timeout) } catch { return }
                        await self?.expireTextRPC(id, run: run, from: process)
                    }
                    deadlineTask = textRoots[.rpcDeadline(stage)]
                    installTextTask(.writer(stage), run: run) { [weak self] in
                        do {
                            try await Task.detached {
                                guard run.claimWrite(id: id), connection.claimWrite() else {
                                    throw NativeCodexTransportError.cancelled
                                }
                                try NativeSubscriptionAttachmentAdmission.publish(memoryPublication) {
                                    if let evidenceStage { dispatchEvidence?.willWrite(evidenceStage) }
                                    try process.write(frame)
                                    if let evidenceStage { dispatchEvidence?.didWrite(evidenceStage) }
                                }
                            }.value
                        } catch { await self?.textWriteFailed(id, run: run, from: process, error: error) }
                    }
                } else {
                    pending = (id, request, continuation)
                    deadlineTask = installConnectionTask(.rpcDeadline(id)) { [weak self] in
                        do { try await Task.sleep(for: timeout) } catch { return }
                        await self?.expire(id, from: process)
                    }
                    let connection = connection
                    installConnectionTask(.writer(id)) { [weak self] in
                        do {
                            try await Task.detached {
                                guard connection.claimWrite() else { throw NativeCodexTransportError.cancelled }
                                try process.write(frame)
                            }.value
                        } catch {
                            await self?.fail(error as? NativeCodexTransportError == .cancelled ? .cancelled : .writeFailed, from: process)
                        }
                    }
                }
            }
        } onCancel: {
            if let run { run.requestCancellation() }
            else { connection.cancel() }
        }
        if let run {
            guard textRun === run, run.isOpen else { throw NativeCodexTransportError.cancelled }
        }
        guard child === process, !terminal, connection.isOpen else { throw NativeCodexTransportError.cancelled }
        if case .initialize = request {
            // The receive loop validated the exact initialize response and opened
            // notification admission synchronously before resuming this continuation.
            // Request admission stays closed until initialized has been written.
            do {
                let initializedFrame = try NativeCodexProtocol.encode(["method": "initialized", "params": [:]])
                try await withTaskCancellationHandler {
                    try await writeConnection(initializedFrame, role: .initialized, from: process)
                } onCancel: { connection.cancel() }
            } catch {
                let failure = connection.cause ?? (error as? NativeCodexTransportError ?? .writeFailed)
                await fail(failure, from: process); throw failure
            }
            guard child === process, !terminal, connection.isOpen else { throw NativeCodexTransportError.cancelled }
            readyForRequests = true
            if let credential = pendingChatGPTCredential {
                let result = try await self.request(.ephemeralChatGPTBearer(credential), timeout: timeout)
                guard try NativeCodexProtocol.acceptEphemeralLogin(result) else {
                    throw NativeCodexTransportError.signedOut
                }
                scopedAccountReady = true
            }
        }
        return result
    }

    /// Only the verified launcher/account owner constructs a transport with this
    /// capability. The general request surface remains generation-disabled.
    func textEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration,
                    accountAdmission: NativeCodexAccountTextAdmission? = nil,
                    transportIdentity: ObjectIdentifier? = nil,
                    dispatchEvidence: NativeSubscriptionDispatchRecord? = nil,
                    input: NativeSubscriptionAttachmentAdmission.CodexInput? = nil) throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        guard allowTextOperations else { throw NativeCodexTransportError.capabilityNotAdmitted }
        guard readyForRequests, !terminal else { throw NativeCodexTransportError.notStarted }
        guard connection.isOpen, !connectionRegistrationClosed else { throw NativeCodexTransportError.cancelled }
        guard textRun == nil, pending == nil else { throw NativeCodexTransportError.busy }
        guard reasoningEffort.map(NativeModelReasoningEffort.isValid) ?? true,
              timeout >= .seconds(1), timeout <= .seconds(120), transcript.utf8.count <= 128 * 1024 else { throw NativeCodexTransportError.invalidRequest }
        guard sequence <= NativeCodexProtocol.maximumRequests - 3 else { throw NativeCodexTransportError.sessionExhausted }
        let run = NativeCodexTextTaskOwnership(accountAdmission: accountAdmission)
        if let accountAdmission {
            guard let transportIdentity, accountAdmission.attach(run, from: transportIdentity) else {
                throw NativeCodexTransportError.cancelled
            }
        }
        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(4096))
        self.accountTextAdmission = accountAdmission
        textRun = run; textRegistrationClosed = false
        textSession = NativeCodexTextSession(id: run.id, model: model, reasoningEffort: reasoningEffort,
            cwd: launchedDirectory, modelProvider: launchedModelProvider,
                                acceptsAdditiveFields: child?.vendorWasVerified == true); textContinuation = pair.continuation
        textDispatchEvidence = dispatchEvidence
        // Install every root on this actor before it can execute. Later callbacks
        // use the retained controller, including termination after work sealing.
        installTextTask(.controller, run: run) { [weak self] in
            for await _ in run.cancellations {
                await self?.cancelText(run: run)
                return
            }
        }
        pair.continuation.onTermination = { reason in
            if case .cancelled = reason { run.requestCancellation() }
        }
        installTextTask(.turnDeadline, run: run) { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.abortText(run: run, error: NativeCodexTransportError.timedOut)
        }
        installTextTask(.start, run: run) { [weak self] in
            await self?.startText(run: run, model: model, reasoningEffort: reasoningEffort, transcript: transcript,
                                 dispatchEvidence: dispatchEvidence, input: accountAdmission?.input ?? input)
        }
        return pair.stream
    }
    private func installTextTask(_ role: NativeCodexTextTaskRole, run: NativeCodexTextTaskOwnership,
                                 operation: @escaping @Sendable () async -> Void) {
        // Callers check admission before entering this non-suspending actor turn.
        // The finite role set cannot be extended after the join snapshot closes.
        guard textRun === run, !textRegistrationClosed, textRoots[role] == nil else { return }
        let hook = textTaskDidReturnBody
        textRoots[role] = Task { await operation(); await hook(role) }
    }
    private func startText(run: NativeCodexTextTaskOwnership, model: String, reasoningEffort: String?, transcript: String,
                           dispatchEvidence: NativeSubscriptionDispatchRecord?,
                           input: NativeSubscriptionAttachmentAdmission.CodexInput?) async {
        do {
            _ = try await request(.textThread(model: model), textRun: run, dispatchEvidence: dispatchEvidence)
            guard textRun === run, run.isOpen, let thread = textSession?.threadID else {
                throw NativeCodexTransportError.cancelled
            }
            _ = try await request(.textTurn(threadID: thread, prompt: transcript, reasoningEffort: reasoningEffort, input: input),
                                  textRun: run, dispatchEvidence: dispatchEvidence)
        } catch { await abortText(run: run, error: error) }
    }
    private func finishText(from process: NativeCodexChildProcess) {
        // Never await this RPC on the persistent reader that must consume it.
        guard child === process, let run = textRun, run.isOpen,
              let thread = textSession?.threadID else { return }
        installTextTask(.unsubscribe, run: run) { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.request(.unloadTextThread(threadID: thread), textRun: run)
                guard try NativeCodexProtocol.acceptUnsubscribe(result, acceptsAdditiveFields: process.vendorWasVerified)
                else { throw NativeCodexTransportError.malformedFrame }
                await self.settleText(run: run)
            } catch { await self.abortText(run: run, error: error) }
        }
    }
    private func settleText(run: NativeCodexTextTaskOwnership) {
        guard textRun === run, !terminal, run.sealSuccess() else { return }
        beginTextJoin(run: run)
    }
    private func beginTextJoin(run: NativeCodexTextTaskOwnership) {
        guard textRun === run, !textRegistrationClosed else { return }
        textRegistrationClosed = true
        // Timers remain retained through return even when their live pointer clears.
        for (role, task) in textRoots {
            switch role { case .turnDeadline, .rpcDeadline: task.cancel(); default: break }
        }
        let roots = textRoots.filter { $0.key != .controller }.map(\.value)
        let controller = textRoots[.controller]
        textJoin = installConnectionTask(.textJoin(run.id)) { [self] in
            for task in roots { await task.value }
            // Keep cancellation dispatch alive throughout business-root joining.
            run.finishController()
            await controller?.value
            await textRootsJoined(run: run)
        }
    }
    private func textRootsJoined(run: NativeCodexTextTaskOwnership) async {
        guard textRun === run else { return }
        if !terminal, (!connection.isOpen || !run.claimPublication()), let process = child {
            // Cancellation may win after the controller's stream has closed.
            // This per-turn observer initiates failure without joining its own
            // enclosing connection task snapshot.
            await fail(.cancelled, from: process)
        }
        guard textRun === run else { return }
        run.markRootsReturned()
        let continuation = textContinuation
        let text = textSession?.text
        textContinuation = nil; textSession = nil; textDispatchEvidence = nil; textRun = nil; textRoots = [:]; textJoin = nil
        // Clear admission before exposing success to legacy stream consumers.
        // No account child/listener/lease is retired on a successful text turn.
        if !terminal, let text { continuation?.yield(.completed(text)); continuation?.finish() }
    }
    private func cancelText(run: NativeCodexTextTaskOwnership) async {
        guard textRun === run, let process = child else { return }
        await fail(.cancelled, from: process)
    }
    private func abortText(run: NativeCodexTextTaskOwnership, error: Error) async {
        guard textRun === run, !textRegistrationClosed, let child else { return }
        await fail(error as? NativeCodexTransportError ?? .cancelled, from: child)
    }
    private func expireTextRPC(_ id: Int, run: NativeCodexTextTaskOwnership, from process: NativeCodexChildProcess) async {
        guard textRun === run, !textRegistrationClosed, pending?.id == id else { return }
        await fail(.timedOut, from: process)
    }
    private func textWriteFailed(_ id: Int, run: NativeCodexTextTaskOwnership,
                                 from process: NativeCodexChildProcess, error: Error) async {
        guard textRun === run, !textRegistrationClosed, pending?.id == id else { return }
        let cancelled = (error as? NativeCodexTransportError) == .cancelled ||
            (error as? NativeRuntimeError) == .cancelled
        await fail(cancelled ? .cancelled : .writeFailed, from: process)
    }

    /// Deliberately unavailable: receiving a dynamic request is not a grant.
    func respondToDynamicTool(threadID: String, turnID: String, callID: String, result: Data) throws {
        throw NativeCodexTransportError.capabilityNotAdmitted
    }

    func cancel() async {
        connection.cancel()
        if !terminal, let process = child { await fail(.cancelled, from: process) }
        else if child == nil, cleanupOwner == nil {
            terminal = true; connectionRegistrationClosed = true; accountContinuation.finish()
        }
        // The observer is outside the frozen callback graph. It joins one
        // bounded process step; pending wait ownership is subsequently polled
        // by that same retained cleanup owner, without new reaper tasks/signals.
        await retirement?.value
        await cleanupOwner?.waitForInitialJoin()
        if cleanupState == .settled { child = nil; connectionResources = nil }
    }
    private func consume(_ bytes: Data, from process: NativeCodexChildProcess) async -> Bool {
        guard child === process, !terminal else { return false }
        guard connection.isOpen else {
            await fail(connection.cause ?? .cancelled, from: process); return false
        }
        outputBytes += bytes.count
        guard outputBytes <= NativeCodexProtocol.maximumSessionOutputBytes else {
            await fail(.outputLimit, from: process); return false
        }
        var rejectionPoint: NativeCodexTextDiagnostic = .frame
        var refusalRecorded = false
        do {
            for line in try decoder.append(bytes) {
                rejectionPoint = .frame
                refusalRecorded = false
                switch try NativeCodexProtocol.decode(line, acceptsAdditiveFields: process.vendorWasVerified) {
                case .response(let id, let value, let failed):
                    rejectionPoint = .responseIdentity
                    guard let current = pending, current.id == id else {
                        NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .codex, check: .identity, kind: .reply)
                        refusalRecorded = true
                        throw NativeCodexTransportError.unexpectedResponse
                    }
                    if !failed, case .initialize = current.request {
                        try NativeCodexProtocol.validateInitializeResult(value, acceptsAdditiveFields: process.vendorWasVerified)
                        initialized = true
                    }
                    if !failed {
                        if case .textThread = current.request { rejectionPoint = .threadShape; try textSession?.startedThread(value) }
                        if case .textTurn = current.request {
                            rejectionPoint = .turnResponse
                            if let event = try textSession?.startedTurn(value),
                               case .dropped = textContinuation?.yield(event) { throw NativeCodexTransportError.outputLimit }
                        }
                    }
                    textRun?.closeWrite(id: current.id)
                    pending = nil; deadlineTask?.cancel(); deadlineTask = nil
                    if failed { current.continuation.resume(throwing: NativeCodexTransportError.remoteFailure) }
                    else { current.continuation.resume(returning: value) }
                case .request(let id, let method, let frame):
                    NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .codex,
                        check: method == "item/tool/call" ? .tool : .approval, kind: .request, method: method)
                    refusalRecorded = true
                    guard !serverIDs.contains(id), serverRequestCount < NativeCodexProtocol.maximumServerRequests else {
                        throw NativeCodexTransportError.unexpectedResponse
                    }
                    serverIDs.append(id); serverRequestCount += 1
                    if textSession?.completed == true {
                        await fail(.capabilityNotAdmitted, from: process); return false
                    }
                    if let textSession {
                        let identity = try NativeCodexMultiplexedFrameFields.identity(frame)
                        guard identity.threadID.map({ NativeCodexWorkspaceSession.exact($0, textSession.threadID ?? "") }) ?? true,
                              identity.turnID.map({ NativeCodexWorkspaceSession.exact($0, textSession.turnID ?? "") }) ?? true else {
                            throw NativeCodexTransportError.unexpectedResponse
                        }
                    }
                    let raw = try NativeSubscriptionStrictJSON.objectFields(frame)
                    guard let rawID = raw[Data("id".utf8)] else { throw NativeCodexTransportError.malformedFrame }
                    let denial = try NativeCodexRequestRefusal(rawID: rawID, method: method)
                    try await writeConnection(denial.bytes, role: .denial(serverRequestCount), from: process)
                case .notification(let method, let value):
                    rejectionPoint = .notification(method)
                    if !NativeCodexProtocol.consumesNotification(method) {
                        if textSession != nil { _ = try textSession?.receive(method: method, frame: value) }
                        else {
                            guard notificationCount < 128 else {throw NativeCodexTransportError.outputLimit}
                            notificationCount += 1
                        }
                        continue
                    }
                    guard initialized else { throw NativeCodexTransportError.unexpectedResponse }
                    if method == "remoteControl/status/changed" {
                        try NativeCodexProtocol.validateDisabledRemoteControl(value, acceptsAdditiveFields: process.vendorWasVerified)
                    } else if method == "account/login/completed", launchedModelProvider != nil {
                        guard awaitingEphemeralLoginCompletion, process.vendorWasVerified,
                              NativeCodexAccountEvent.isEphemeralLoginCompletion(value) else {
                            throw NativeCodexTransportError.malformedFrame
                        }
                        awaitingEphemeralLoginCompletion = false
                    } else if method == "account/updated" || method == "account/login/completed" {
                        if let event = try NativeCodexAccountEvent.decode(method: method, frame: value) {
                            if case .dropped = accountContinuation.yield(event) { throw NativeCodexTransportError.outputLimit }
                        }
                    } else if textSession != nil {
                        if textSession?.completed == true {
                            rejectionPoint = .postTerminal
                            // Only an owned close can change lifecycle after the terminal.
                            guard method == "thread/closed", let p = (try JSONSerialization.jsonObject(with: value) as? [String: Any])?["params"] as? [String: Any],
                                  p["threadId"] as? String == textSession?.threadID else { throw NativeCodexTransportError.unexpectedResponse }
                        } else {
                            let awaitingTurnReply: Bool
                            if case .textTurn? = pending?.request { awaitingTurnReply = true }
                            else { awaitingTurnReply = false }
                            let event = try textSession?.receive(method: method, frame: value, awaitingTurnReply: awaitingTurnReply)
                            if method == "thread/tokenUsage/updated" {
                                textDispatchEvidence?.observeCodexUsage(textSession?.lastContextUsage)
                            }
                            if method == "warning" { discardedTextWarningCount += 1 }
                            if let event {
                                if case .completed = event { textRoots[.turnDeadline]?.cancel(); finishText(from: process) }
                                else if case .dropped = textContinuation?.yield(event) { throw NativeCodexTransportError.outputLimit }
                            }
                        }
                    } else {
                        throw NativeCodexTransportError.unexpectedResponse
                    }
                    if textSession == nil {
                        guard notificationCount < 128 else { throw NativeCodexTransportError.outputLimit }
                        receivedNotificationMethods.append(method); notificationCount += 1
                    }
                }
                guard !terminal else { return false }
            }
            return true
        } catch {
            if !refusalRecorded, NativeCodexProtocol.isRefusal(error) { NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .codex) }
            let transportError = error as? NativeCodexTransportError ?? .malformedFrame
            // Text-enabled owners also perform catalog preflight before a textSession
            // exists. Keep that rejection observable without changing account-only clients.
            await fail(allowTextOperations ? NativeCodexTextDiagnostic.decorate(transportError, at: rejectionPoint) : transportError, from: process); return false
        }
    }
    private func expire(_ id: Int, from process: NativeCodexChildProcess) async {
        guard pending?.id == id else { return }
        await fail(.timedOut, from: process)
    }
    private func ended(_ process: NativeCodexChildProcess) async {
        do {
            try decoder.finish(); connection.endReading(.validatedEOF)
            await fail(.childExited, from: process)
        } catch {
            connection.endReading(.rejectedEOF)
            await fail(.malformedFrame, from: process)
        }
    }
    private func fail(_ error: NativeCodexTransportError, from process: NativeCodexChildProcess) async {
        guard child === process, !terminal else { return }
        connection.seal(error)
        connection.endReading(.abandoned)
        let error = connection.cause ?? error
        terminal = true; readyForRequests = false
        accountTextAdmission?.fail(error)
        accountContinuation.finish()
        textRun?.sealFailure(error)
        for task in textRoots.values { task.cancel() }
        textContinuation?.finish(throwing: error); textContinuation = nil; textSession = nil; textDispatchEvidence = nil
        deadlineTask?.cancel(); deadlineTask = nil
        let continuation = pending?.continuation; pending = nil
        continuation?.resume(throwing: error)
        // This final per-turn observer must enroll before connection registration
        // closes. No included callback waits for the connection observer.
        if let run = textRun { beginTextJoin(run: run) }
        connectionRegistrationClosed = true
        for (role, task) in connectionRoots {
            if case .rpcDeadline = role { task.cancel() }
        }
        let roots = Array(connectionRoots.values)
        process.stop()
        let step = Task { await process.retireWithoutReaper() }
        let processWait = NativeRuntimeCleanupOwner(); processWaitOwner = processWait
        processWait.begin(tasks: [step], finalObservation: { process.processWaitCleanupState })
        let joined = Task {
            for root in roots { await root.value }
            process.closePipesAfterIOJoined()
            await step.value
        }
        retirement = joined
        let owner = NativeRuntimeCleanupOwner(); cleanupOwner = owner
        let connection = connection
        owner.begin(tasks: [joined], finalObservation: {
            guard connection.readDisposition != .pending else { return .pending }
            return process.physicalCleanupState
        })
    }
}
