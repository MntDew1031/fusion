import Foundation

/// One-run transport. No account methods, global capability or persistent session.
actor NativeCodexWorkspaceTransport {
    struct Limits: Sendable {
        let frameBytes: Int
        let incomingBytes: Int
        let outgoingBytes: Int
        init(frameBytes: Int, incomingBytes: Int, outgoingBytes: Int) throws {
            guard (1024...4_194_304).contains(frameBytes), (frameBytes...16_777_216).contains(incomingBytes),
                  (frameBytes...16_777_216).contains(outgoingBytes) else { throw NativeSubscriptionToolError.limit }
            self.frameBytes=frameBytes; self.incomingBytes=incomingBytes; self.outgoingBytes=outgoingBytes
        }
    }
    struct Metrics: Sendable { var incomingBytes=0; var outgoingBytes=0; var frames=0; var maximumFrameBytes=0 }
    private nonisolated let process: NativeCodexChildProcess
    private nonisolated let writer: Writer
    private let limits: Limits
    private var reader: Task<Void,Never>?
    private nonisolated let ownership = NativeCodexWorkspaceTransportOwnership()
    private let cleanupOwner = NativeRuntimeCleanupOwner()
    private var processWaitOwner: NativeRuntimeCleanupOwner?
    private var roots: [NativeCodexWorkspaceTransportTaskRole: Task<Void, Never>] = [:]
    private var registrationClosed = false
    private var acceptingWrites = true
    private var writeSequence = 0
    private var retirement: Task<Void, Never>?
    private var finishTask: Task<Metrics, Error>?
    private let taskDidReturnBody: @Sendable (NativeCodexWorkspaceTransportTaskRole) async -> Void
    var cleanupState: NativeRuntimeCleanupState { cleanupOwner.state }
    private var buffer=Data()
    private var pending: (id:Int, continuation:CheckedContinuation<Data,Error>)?
    private var eofWaiter: CheckedContinuation<Void,Error>?
    private var eof=false
    private var failure: Error?
    private var sequence=0
    private(set) var metrics=Metrics()
    private let receive: @Sendable (Data) async throws -> Void
    private let ended: @Sendable (Error?) async -> Void
    /// Raw capture is fixture-only injected storage; no production logger.
    private let capture: @Sendable (Data) throws -> Void

    init(process: NativeCodexChildProcess, limits: Limits,
         receive: @escaping @Sendable (Data) async throws -> Void,
         ended: @escaping @Sendable (Error?) async -> Void,
         capture: @escaping @Sendable (Data) throws -> Void = { _ in },
         taskDidReturnBody: @escaping @Sendable (NativeCodexWorkspaceTransportTaskRole) async -> Void = { _ in }) {
        self.taskDidReturnBody=taskDidReturnBody
        self.process=process; self.limits=limits; self.receive=receive; self.ended=ended; self.capture=capture
        writer=Writer(process:process,ownership:ownership,limit:limits.outgoingBytes,frameLimit:limits.frameBytes)
    }
    deinit {
        ownership.cancel(); process.stop()
        if retirement == nil {
            let process = process, ownership = ownership, roots = Array(roots.values)
            let step = Task.detached { await process.retireWithoutReaper() }
            let wait = NativeRuntimeCleanupOwner()
            wait.begin(tasks: [step], finalObservation: { process.processWaitCleanupState })
            let joined = Task.detached {
                for root in roots { await root.value }
                process.closePipesAfterIOJoined()
                await step.value
            }
            cleanupOwner.begin(tasks: [joined], finalObservation: { ownership.observe(process.physicalCleanupState) })
        }
    }
    nonisolated func cancelAdmission() { ownership.cancel(); process.stop() }

    @discardableResult
    private func install(_ role: NativeCodexWorkspaceTransportTaskRole,
                         body: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
        guard !registrationClosed, roots[role] == nil else { return nil }
        let hook = taskDidReturnBody
        let task = Task { await body(); await hook(role) }
        roots[role] = task
        return task
    }
    func startReading() {
        guard reader == nil, !registrationClosed else { return }
        guard !ownership.isCancelled else { fail(NativeCodexTransportError.cancelled); return }
        let process = process, ownership = ownership
        install(.controller) { [weak self] in
            for await _ in ownership.signals {
                await self?.fail(NativeCodexTransportError.cancelled)
                break
            }
        }
        // receive/ended bodies belong to this root. They may seal caller state,
        // but must never await this transport's enclosing cleanup receipt.
        reader = install(.reader) { [weak self] in
            do {
                while let bytes = try await Task.detached(operation: { try process.readChunk() }).value {
                    guard let self else { process.stop(); return }
                    try await self.ingest(bytes)
                }
                await self?.finishInput()
            } catch { await self?.fail(error) }
        }
    }
    /// Fixture observation only; this is not full transport cleanup evidence.
    func waitForReaderReturnForTesting() async { await reader?.value }

    func observeCommandSettlement(_ commands: NativeSubscriptionCommandOwnership) {
        // The final physical receipt supplies this notification. Reader return
        // or child exit alone cannot release command/account ownership.
        ownership.attach(commands)
    }
    func request(method:String,params:[String:Any],dispatchEvidence:NativeSubscriptionDispatchRecord? = nil,
                 memoryPublication:NativeComposerMemoryPublication? = nil) async throws -> Data {
        guard memoryPublication == nil || method == "turn/start" else { throw NativeRuntimeError.unsafeCapabilities }
        guard reader != nil else { throw ownership.isCancelled ? NativeCodexTransportError.cancelled : .notStarted }
        guard acceptingWrites,!registrationClosed,!ownership.isCancelled,failure == nil,!eof,pending == nil,sequence<8 else { throw failure ?? NativeSubscriptionToolError.busy }
        sequence += 1; let id=sequence
        let bytes=try NativeCodexProtocol.encode(["id":id,"method":method,"params":params])
        dispatchEvidence?.observeCodexFrame(bytes)
        let evidenceStage: NativeSubscriptionDispatchRecord.WriteStage? = method == "thread/start" ? .model : (method == "turn/start" ? .input : nil)
        let result: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending=(id,continuation)
                let writer=writer, ownership=ownership
                install(.requestWriter(id)) { [weak self] in
                    do { try await Task.detached {
                        guard !ownership.isCancelled else { throw NativeCodexTransportError.cancelled }
                        try writer.write(bytes,admission:nil,dispatchEvidence:dispatchEvidence,evidenceStage:evidenceStage,
                                         memoryPublication:memoryPublication)
                    }.value }
                    catch { await self?.fail(error) }
                }
            }
        } onCancel: { self.cancelAdmission() }
        if let failure { throw failure }
        guard !ownership.isCancelled else { throw NativeCodexTransportError.cancelled }
        return result
    }
    func notifyInitialized() async throws {
        try await write(try NativeCodexProtocol.encode(["method":"initialized","params":[:]]),admission:nil)
    }
    func publish(_ reply:NativeSubscriptionPreparedReply,admission:NativeSubscriptionPublicationAdmission) async throws {
        try await write(reply.bytes,admission:admission)
    }
    private func write(_ bytes:Data,admission:NativeSubscriptionPublicationAdmission?) async throws {
        guard reader != nil else { throw ownership.isCancelled ? NativeCodexTransportError.cancelled : .notStarted }
        if let failure { throw failure }
        guard acceptingWrites,!registrationClosed,!ownership.isCancelled,writeSequence < 4096 else {
            throw NativeCodexTransportError.cancelled
        }
        writeSequence += 1
        let role = NativeCodexWorkspaceTransportTaskRole.writer(writeSequence)
        let writer=writer, ownership=ownership, hook=taskDidReturnBody
        let task = Task { () -> Result<Void, Error> in
            let result: Result<Void, Error>
            do {
                try await Task.detached {
                    guard !ownership.isCancelled else { throw NativeCodexTransportError.cancelled }
                    try writer.write(bytes,admission:admission)
                }.value
                result = .success(())
            } catch { result = .failure(error) }
            await hook(role)
            return result
        }
        roots[role] = Task { _ = await task.value }
        try await withTaskCancellationHandler {
            try await task.value.get()
        } onCancel: { self.cancelAdmission() }
        if let failure { throw failure }
        guard !ownership.isCancelled else { throw NativeCodexTransportError.cancelled }
    }
    private func ingest(_ bytes:Data) async throws {
        guard !ownership.isCancelled,failure == nil,!eof,metrics.incomingBytes<=limits.incomingBytes-bytes.count else { throw NativeSubscriptionToolError.transfer }
        metrics.incomingBytes += bytes.count; try capture(bytes)
        for byte in bytes {
            if byte == 10 {
                guard !buffer.isEmpty else { throw NativeSubscriptionToolError.invalidJSON }
                let frame=buffer;buffer=Data();metrics.frames += 1
                metrics.maximumFrameBytes=max(metrics.maximumFrameBytes,frame.count+1)
                guard metrics.frames<=4096 else { throw NativeSubscriptionToolError.limit }
                try await consume(frame)
            } else {
                guard buffer.count<limits.frameBytes-1 else { throw NativeSubscriptionToolError.transfer }
                buffer.append(byte)
            }
        }
    }
    func publishRefusal(_ refusal: NativeCodexRequestRefusal) async throws {
        NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .codex,
            check: refusal.isTool ? .tool : .approval, kind: .request, method: refusal.method)
        try await write(refusal.bytes,admission:nil)
    }
    private func consume(_ frame:Data) async throws {
        do { try await consumeFrame(frame) }
        catch {
            if NativeCodexProtocol.isRefusal(error) { NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .codex) }
            throw error
        }
    }
    private func consumeFrame(_ frame:Data) async throws {
        guard !ownership.isCancelled,failure == nil else { throw failure ?? NativeCodexTransportError.cancelled }
        let fields=try NativeSubscriptionStrictJSON.objectFields(frame,maximumBytes:limits.frameBytes-1)
        if fields[Data("method".utf8)] != nil {
            do {
                try await receive(frame)
                guard !ownership.isCancelled,failure == nil else { throw failure ?? NativeCodexTransportError.cancelled }
            }
            catch let refusal as NativeCodexRequestRefusal {
                try await publishRefusal(refusal)
                return
            }
            catch {
                // Denial carries only the validated original RPC identifier;
                // neither the unknown method nor any arguments are echoed.
                if let id=fields[Data("id".utf8)],
                   (try? JSONDecoder().decode(Int64.self,from:id)) != nil || (fields[Data("id".utf8)].flatMap {try? JSONDecoder().decode(String.self,from:$0)}) != nil {
                    var denied=Data("{\"id\":".utf8);denied.append(id)
                    denied.append(Data(",\"error\":{\"code\":-32601,\"message\":\"Fusion has not admitted this operation.\"}}\n".utf8))
                    try? await write(denied,admission:nil)
                }
                throw error
            }
            return
        }
        let message=try NativeCodexProtocol.decode(frame, acceptsAdditiveFields: process.vendorWasVerified)
        guard case let .response(id,_,failed)=message,let pending,pending.id==id else {
            NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .codex, check: .identity, kind: .reply)
            throw NativeSubscriptionToolError.invalidIdentity
        }
        self.pending=nil
        if failed { pending.continuation.resume(throwing:NativeCodexTransportError.remoteFailure) }
        else if let result=fields[Data("result".utf8)] { pending.continuation.resume(returning:result) }
        else { pending.continuation.resume(throwing:NativeSubscriptionToolError.invalidJSON) }
    }
    private func finishInput() async {
        if failure != nil { return }
        guard buffer.isEmpty,pending == nil,!ownership.isCancelled,!process.isStopping else {
            fail(NativeCodexTransportError.childExited); return
        }
        eof=true;eofWaiter?.resume();eofWaiter=nil
        await ended(nil)
    }
    private func fail(_ error:Error) {
        guard failure == nil else { return }
        let error: Error = ownership.isCancelled ? NativeCodexTransportError.cancelled : error
        failure=error;cancelAdmission();acceptingWrites=false
        pending?.continuation.resume(throwing:error);pending=nil
        eofWaiter?.resume(throwing:error);eofWaiter=nil
        let ended = ended
        install(.failureNotification) { await ended(error) }
        beginRetirement(cancel: true)
    }
    private func beginRetirement(cancel: Bool) {
        guard retirement == nil else { return }
        acceptingWrites=false;registrationClosed=true
        ownership.finishController()
        let process=process, ownership=ownership, snapshot=Array(roots.values)
        if cancel { process.stop() }
        let step = Task {
            if cancel { await process.retireWithoutReaper() }
            else if await process.waitForExit(timeout: .seconds(3)) == .running {
                // EOF without child exit cannot be a successful result.
                await process.retireWithoutReaper()
            }
        }
        let wait = NativeRuntimeCleanupOwner(); processWaitOwner=wait
        wait.begin(tasks: [step], finalObservation: { process.processWaitCleanupState })
        let joined = Task {
            for root in snapshot { await root.value }
            process.closePipesAfterIOJoined()
            await step.value
        }
        retirement=joined
        cleanupOwner.begin(tasks: [joined], finalObservation: { ownership.observe(process.physicalCleanupState) })
    }
    func finishNaturally() async throws -> Metrics {
        guard reader != nil else { throw ownership.isCancelled ? NativeCodexTransportError.cancelled : .notStarted }
        if let finishTask { return try await finishResult(finishTask) }
        guard !registrationClosed,!ownership.isCancelled,failure == nil else {
            throw failure ?? NativeCodexTransportError.cancelled
        }
        acceptingWrites=false
        let task = Task { try await self.performNaturalFinish() }
        finishTask=task
        return try await finishResult(task)
    }
    private func finishResult(_ task: Task<Metrics, Error>) async throws -> Metrics {
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { self.cancelAdmission() }
        if let failure { throw failure }
        guard !ownership.isCancelled else { throw NativeCodexTransportError.cancelled }
        return result
    }
    private func performNaturalFinish() async throws -> Metrics {
        let writers=roots.filter { role,_ in
            switch role { case .writer,.requestWriter: true; default: false }
        }.map(\.value)
        let writer=writer, hook=taskDidReturnBody
        guard !registrationClosed else { throw failure ?? NativeCodexTransportError.cancelled }
        let close = Task { () -> Result<Void, Error> in
            for task in writers { await task.value }
            let result: Result<Void, Error>
            do { try await Task.detached { try writer.closeInput() }.value; result = .success(()) }
            catch { result = .failure(error) }
            await hook(.closeInput)
            return result
        }
        roots[.closeInput] = Task { _ = await close.value }
        do {
            try await close.value.get()
            if !eof {
                if let failure { throw failure }
                try await withCheckedThrowingContinuation { eofWaiter=$0 }
            }
            await reader?.value
            if let failure { throw failure }
            beginRetirement(cancel: false)
            await retirement?.value
            await cleanupOwner.waitForInitialJoin()
            if let failure { throw failure }
            guard !ownership.isCancelled else { throw NativeCodexTransportError.cancelled }
            guard process.exitObservation == .exited(0),cleanupState == .settled,
                  buffer.isEmpty,pending == nil else { throw NativeCodexTransportError.childExited }
            metrics.outgoingBytes=writer.totalWritten
            return metrics
        } catch { fail(error); throw error }
    }
    func cancelAndDrain() async -> Bool {
        cancelAdmission()
        fail(NativeCodexTransportError.cancelled)
        beginRetirement(cancel: true)
        await retirement?.value
        await cleanupOwner.waitForInitialJoin()
        return cleanupState == .settled
    }

    /// All writers for this exact child pass this lock. Ticket admission occurs
    /// AFTER acquiring it, directly before the physical child write (no await).
    private final class Writer: @unchecked Sendable {
        private let lock=NSLock()
        private let process:NativeCodexChildProcess
        private let ownership:NativeCodexWorkspaceTransportOwnership
        private let limit:Int,frameLimit:Int
        private var total=0
        var totalWritten:Int {lock.withLock{total}}
        init(process:NativeCodexChildProcess,ownership:NativeCodexWorkspaceTransportOwnership,limit:Int,frameLimit:Int){self.process=process;self.ownership=ownership;self.limit=limit;self.frameLimit=frameLimit}
        func write(_ bytes:Data,admission:NativeSubscriptionPublicationAdmission?,
                   dispatchEvidence:NativeSubscriptionDispatchRecord? = nil,
                   evidenceStage:NativeSubscriptionDispatchRecord.WriteStage? = nil,
                   memoryPublication:NativeComposerMemoryPublication? = nil) throws {
            lock.lock();defer{lock.unlock()}
            guard !bytes.isEmpty,bytes.last==10,bytes.count<=frameLimit,total<=limit-bytes.count else { throw NativeSubscriptionToolError.transfer }
            guard !ownership.isCancelled else { throw NativeCodexTransportError.cancelled }
            if let admission { try admission.perform { try process.write(bytes) } }
            else {
                try NativeSubscriptionAttachmentAdmission.publish(memoryPublication) {
                    if let evidenceStage { dispatchEvidence?.willWrite(evidenceStage) }
                    try process.write(bytes)
                    if let evidenceStage { dispatchEvidence?.didWrite(evidenceStage) }
                }
            }
            total += bytes.count
        }
        func closeInput() throws { lock.lock();defer{lock.unlock()};try process.closeInput() }
    }
}
