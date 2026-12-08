import Darwin
import Foundation

/// Bounded duplex pipes for one reserved Claude workspace turn. This type never
/// owns an account or grants tools. Its caller retains both until final delivery.
final class NativeClaudeWorkspaceTransport: @unchecked Sendable {
    struct Limits: Sendable {
        var frameBytes = 4_194_304
        var stdoutBytes = 100_663_296
        var stdinBytes = 33_554_432
        var mailboxBytes = 8_388_608
        var mailboxFrames = 128
        var controlBytes = 65_536
        var controlFrames = 8
        var nonToolInputBytes = 1_048_576
        static let production = Self()
        fileprivate func validate() throws {
            let p = Self.production
            guard frameBytes > 1, frameBytes <= p.frameBytes,
                  stdoutBytes > 0, stdoutBytes <= p.stdoutBytes,
                  stdinBytes > 0, stdinBytes <= p.stdinBytes,
                  mailboxBytes > 0, mailboxBytes <= p.mailboxBytes,
                  mailboxFrames > 0, mailboxFrames <= p.mailboxFrames,
                  controlBytes > 0, controlBytes <= p.controlBytes,
                  controlFrames > 0, controlFrames <= p.controlFrames,
                  nonToolInputBytes > 0, nonToolInputBytes <= p.nonToolInputBytes else {
                throw NativeSubscriptionToolError.limit
            }
        }
    }
    struct Metrics: Sendable, Equatable {
        var stdoutBytes = 0
        /// Attempted admitted frames, including a frame whose physical write fails.
        var stdinBytes = 0
        var frames = 0
    }
    private enum WriteKind { case control, input, tool }
    private let process: NativeClaudeAccountProcess
    private let admission: NativeSubscriptionCancellationAdmission
    private let limits: Limits
    private let dispatchEvidence: NativeSubscriptionDispatchRecord?
    private let lock = NSLock()
    private let readerQueue = DispatchQueue(label: "Fusion.Claude.Workspace.Reader")
    private let writerQueue = DispatchQueue(label: "Fusion.Claude.Workspace.Writer")
    private var started = false
    private var failure: Error?
    private var writeClosed = false
    private var naturalFinishStarted = false
    private var acceptsTrailingFrames = false
    private var eof = false
    private var readerDone = false
    private var frames: [Data] = []
    private var mailboxBytes = 0
    private var frameWaiter: CheckedContinuation<Data?, Error>?
    private var readerWaiters: [CheckedContinuation<Void, Never>] = []
    private var controls = 0
    private var controlBytes = 0
    private var nonToolBytes = 0
    private var writes = 0
    private var toolInFlight = false
    private var inputSent = false
    private var inputWriteCompleted = false
    private var metrics = Metrics()
    private var drainAttempt: (id: UUID, task: Task<Bool, Never>)?
    private var naturallyFinished = false
    private var ioJoined = false
    private var cleanupUnknown = false

    var recordedFailure: Error? { lock.withLock { failure } }

    var cleanupState: NativeRuntimeCleanupState {
        let observation = process.settlementObservation
        return lock.withLock {
            if observation == .ownershipUnknown { cleanupUnknown = true }
            if cleanupUnknown { return .ownershipUnknown }
            return ioJoined && observation == .confirmed ? .settled : .pending
        }
    }

    init(process: NativeClaudeAccountProcess, admission: NativeSubscriptionCancellationAdmission,
         limits: Limits = .production, dispatchEvidence: NativeSubscriptionDispatchRecord? = nil) throws {
        try limits.validate()
        try admission.check()
        self.process = process; self.admission = admission
        self.limits = limits
        self.dispatchEvidence = dispatchEvidence
    }

    func startReading() throws {
        try checkProgress()
        try lock.withLock {
            guard !started, failure == nil else { throw NativeSubscriptionToolError.invalidPhase }
            started = true
            readerQueue.async { [self] in readLoop() }
        }
    }

    /// One consumer only. The mailbox is bounded even while that consumer awaits
    /// native work. Only the real pipe EOF yields nil; EAGAIN keeps the reader alive.
    func nextFrame() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    if let failure { continuation.resume(throwing: failure) }
                    else if !started || frameWaiter != nil {
                        continuation.resume(throwing: NativeSubscriptionToolError.invalidPhase)
                    } else if !frames.isEmpty {
                        let frame = frames.removeFirst(); mailboxBytes -= frame.count
                        continuation.resume(returning: frame)
                    } else if eof { continuation.resume(returning: nil) }
                    else { frameWaiter = continuation }
                }
            }
        } onCancel: { self.cancelAdmission() }
    }

    /// Only locally encoded fixed handshake envelopes reach this method. The
    /// protocol session, not this pipe layer, establishes their meaning/identity.
    func sendControl(_ bytes: Data) async throws { try await enqueue(bytes, kind: .control, ticket: nil) }
    func sendInput(_ bytes: Data) async throws { try await enqueue(bytes, kind: .input, ticket: nil) }
    func sendInput(_ input: NativeClaudeTextProtocol.Input,
                   memoryPublication: NativeComposerMemoryPublication?) async throws {
        try await enqueue(input.bytes, kind: .input, ticket: nil, imageAllowance: input.imageAllowance,
                          memoryPublication: memoryPublication)
    }
    func publish(_ reply: NativeSubscriptionPreparedReply,
                 admission ticket: NativeSubscriptionPublicationAdmission) async throws {
        guard case .claude = reply.identity.scope else { throw NativeSubscriptionToolError.unsupported }
        try await enqueue(reply.bytes, kind: .tool, ticket: ticket)
    }

    private func enqueue(_ bytes: Data, kind: WriteKind,
                         ticket: NativeSubscriptionPublicationAdmission?, imageAllowance: Int = 0,
                         memoryPublication: NativeComposerMemoryPublication? = nil) async throws {
        do {
            try checkProgress()
            guard bytes.count > 1, bytes.count <= limits.frameBytes else {
                throw NativeClaudeWorkspaceDiagnostic.transferFailure(.outboundFrameLength)
            }
            guard bytes.last == 10, !bytes.dropLast().contains(10) else {
                throw NativeClaudeWorkspaceDiagnostic.transferFailure(.outboundFrameFraming)
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    do {
                        try lock.withLock {
                            if let failure { throw failure }
                            guard started, !writeClosed else { throw NativeSubscriptionToolError.invalidPhase }
                            guard bytes.count <= limits.stdinBytes - metrics.stdinBytes else {
                                throw NativeClaudeWorkspaceDiagnostic.transferFailure(.stdinByteLimit)
                            }
                            switch kind {
                            case .control:
                                guard controls < limits.controlFrames else {
                                    throw NativeClaudeWorkspaceDiagnostic.transferFailure(.controlFrameLimit)
                                }
                                guard bytes.count <= limits.controlBytes - controlBytes else {
                                    throw NativeClaudeWorkspaceDiagnostic.transferFailure(.controlByteLimit)
                                }
                                guard bytes.count <= limits.nonToolInputBytes - nonToolBytes else {
                                    throw NativeClaudeWorkspaceDiagnostic.transferFailure(.nonToolInputByteLimit)
                                }
                                controls += 1; controlBytes += bytes.count; nonToolBytes += bytes.count
                            case .input:
                                guard !inputSent else {
                                    throw NativeClaudeWorkspaceDiagnostic.transferFailure(.duplicateInput)
                                }
                                guard bytes.count - imageAllowance <= limits.nonToolInputBytes - nonToolBytes else {
                                    throw NativeClaudeWorkspaceDiagnostic.transferFailure(.nonToolInputByteLimit)
                                }
                                inputSent = true; nonToolBytes += bytes.count - imageAllowance
                            case .tool:
                                guard !toolInFlight, ticket != nil else { throw NativeSubscriptionToolError.invalidPhase }
                                toolInFlight = true
                            }
                            metrics.stdinBytes += bytes.count; writes += 1
                            // Enqueue under the same lock as admission so a finish
                            // barrier cannot overtake a reserved, not-yet-queued write.
                            writerQueue.async { [self] in
                                let result: Result<Void, Error> = Result {
                                    try checkProgress()
                                    let write = {
                                        // Vault revocation can synchronously wait for this exact
                                        // input. Bound it independently of the whole generation.
                                        let memoryDeadline = memoryPublication.map { _ in
                                            ContinuousClock.now.advanced(by: .seconds(1))
                                        }
                                        if case .input = kind { self.dispatchEvidence?.willWrite(.input) }
                                        try self.process.write(bytes, admission: self.admission, checkProgress: {
                                            if let memoryDeadline, ContinuousClock.now >= memoryDeadline {
                                                throw NativeClaudeAccountError.writeFailed
                                            }
                                            try self.checkProgress()
                                        })
                                        if case .input = kind {
                                            self.lock.withLock { self.inputWriteCompleted = true }
                                            self.dispatchEvidence?.didWrite(.input)
                                        }
                                    }
                                    if let ticket { try ticket.perform(write) }
                                    else { try NativeSubscriptionAttachmentAdmission.publish(memoryPublication, write: write) }
                                }
                                if case .failure(let error) = result { fail(error) }
                                lock.withLock {
                                    writes -= 1
                                    switch kind {
                                    case .control: controls -= 1; controlBytes -= bytes.count
                                    case .input: break
                                    case .tool: toolInFlight = false
                                    }
                                }
                                continuation.resume(with: result)
                            }
                        }
                    } catch { continuation.resume(throwing: error) }
                }
            } onCancel: { self.cancelAdmission() }
        } catch {
            // A partial physical write and a queue overflow are both terminal.
            // No payload is retried on this child or on a replacement process.
            fail(error); throw error
        }
    }

    /// Called only after the protocol's terminal candidate and local callbacks
    /// settle. It does not finish the shared budget or revoke the project fence.
    func finishNaturally(onTrailingFrame: (@Sendable (Data) async throws -> Void)? = nil) async throws -> Metrics {
        do {
            try checkProgress()
            try lock.withLock {
                if let failure { throw failure }
                guard started, !naturalFinishStarted, writes == 0, (frames.isEmpty || onTrailingFrame != nil), frameWaiter == nil else {
                    throw NativeSubscriptionToolError.invalidPhase
                }
                acceptsTrailingFrames = onTrailingFrame != nil
                naturalFinishStarted = true; writeClosed = true
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    writerQueue.async { [self] in
                        continuation.resume(with: Result { try checkProgress(); try process.closeInput() })
                    }
                }
                if let onTrailingFrame {
                    while let frame = try await nextFrame() { try await onTrailingFrame(frame) }
                }
                await joinReader()
                try checkProgress()
            } onCancel: { self.cancelAdmission() }
            return try lock.withLock {
                if let failure { throw failure }
                guard eof, readerDone, frames.isEmpty, process.exitCode == 0, !process.isStopping else {
                    throw NativeClaudeAccountError.childExited
                }
                ioJoined = true
                naturallyFinished = true
                return metrics
            }
        } catch { fail(error); throw error }
    }

    /// Synchronous and safe from a cancellation handler: authority closes before
    /// any actor hop or drain. The exact process remains retained by this owner.
    func cancelAdmission() { fail(NativeClaudeAccountError.cancelled) }

    /// Concurrent callers join one attempt. A failed completed attempt can be
    /// retried, but never clears account ownership or pretends an exit was seen.
    func cancelAndDrain() async -> Bool {
        // The shared native session's destructor asks for drain even after its
        // successful finish. A verified exited child needs no cancellation;
        // revoking here would invalidate the owner's pending final delivery.
        if lock.withLock({ naturallyFinished }) { return true }
        cancelAdmission()
        let attempt: (id: UUID, task: Task<Bool, Never>) = lock.withLock {
            if let drainAttempt { return drainAttempt }
            let id = UUID()
            let task = Task { [self] in
                let processDrained = await process.drain()
                await joinReader()
                await withCheckedContinuation { continuation in
                    writerQueue.async { [self] in
                        try? process.closeInput()
                        continuation.resume()
                    }
                }
                let joined = lock.withLock {
                    // Failure permanently closes startReading/enqueue admission;
                    // an unstarted reader can no longer appear after this proof.
                    ioJoined = failure != nil && writeClosed && (readerDone || !started) && writes == 0
                    return ioJoined
                }
                return processDrained && joined
            }
            let attempt = (id: id, task: task); drainAttempt = attempt
            return attempt
        }
        let result = await attempt.task.value
        lock.withLock {
            if drainAttempt?.id == attempt.id {
                if !result { drainAttempt = nil }
            }
        }
        return result
    }

    /// Late process settlement may outlive the account/run. Only joined I/O
    /// permits the exact registry to observe it; EOF alone is insufficient.
    func observeCommandVendorAfterIOJoin(_ ownership: NativeSubscriptionCommandOwnership) {
        guard ownership.publicationFence === admission.fence,
              lock.withLock({ ioJoined }) else { return }
        ownership.observeVendorProcessAfterReaderJoin(process)
    }

    private func checkProgress() throws {
        if let failure = lock.withLock({ failure }) { throw failure }
        try admission.check()
    }

    private func fail(_ error: Error) {
        let waiter = lock.withLock { () -> CheckedContinuation<Data?, Error>? in
            if failure == nil { failure = error }
            writeClosed = true; frames.removeAll(); mailboxBytes = 0
            let waiter = frameWaiter; frameWaiter = nil
            return waiter
        }
        admission.cancel()
        process.stop()
        waiter?.resume(throwing: error)
    }

    private func readLoop() {
        defer {
            let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                readerDone = true; let waiters = readerWaiters; readerWaiters.removeAll(); return waiters
            }
            for waiter in waiters { waiter.resume() }
        }
        var pending = Data()
        do {
            while true {
                try checkProgress()
                let exit = process.exitCode // Also settle helpers retaining stdout.
                if lock.withLock({ eof }) {
                    if exit != nil { return }
                    usleep(1_000); continue
                }
                guard let bytes = try process.readAvailable() else {
                    guard pending.isEmpty else { throw NativeClaudeWorkspaceDiagnostic.transferFailure(.unterminatedStdoutFrame) }
                    let waiter = lock.withLock { () -> CheckedContinuation<Data?, Error>? in
                        eof = true; let waiter = frameWaiter; frameWaiter = nil; return waiter
                    }
                    waiter?.resume(returning: nil)
                    continue
                }
                if bytes.isEmpty { usleep(1_000); continue }
                try lock.withLock {
                    guard bytes.count <= limits.stdoutBytes - metrics.stdoutBytes else {
                        throw NativeClaudeWorkspaceDiagnostic.transferFailure(.stdoutByteLimit)
                    }
                    metrics.stdoutBytes += bytes.count
                }
                var start = bytes.startIndex
                while start < bytes.endIndex {
                    let newline = bytes[start...].firstIndex(of: 10)
                    let end = newline ?? bytes.endIndex
                    let count = bytes.distance(from: start, to: end)
                    // Reserve the LF even for a partial frame; no large temporary
                    // append may bypass the per-frame limit.
                    guard count < limits.frameBytes - pending.count else {
                        throw NativeClaudeWorkspaceDiagnostic.transferFailure(.inboundFrameByteLimit)
                    }
                    pending.append(contentsOf: bytes[start..<end])
                    if let newline {
                        guard !pending.isEmpty else { throw NativeClaudeWorkspaceDiagnostic.transferFailure(.emptyStdoutFrame) }
                        try deliver(pending); pending = Data()
                        start = bytes.index(after: newline)
                    } else { start = end }
                }
            }
        } catch { fail(error) }
    }

    private func deliver(_ frame: Data) throws {
        while true {
            let (accepted, waiter) = try lock.withLock { () throws -> (Bool, CheckedContinuation<Data?, Error>?) in
                if let failure { throw failure }
                // Only the terminal reducer may consume late informational frames.
                guard !naturalFinishStarted || acceptsTrailingFrames else { throw NativeSubscriptionToolError.invalidPhase }
                if frameWaiter == nil {
                    let full = frames.count >= limits.mailboxFrames
                    if full && !inputWriteCompleted {
                        throw NativeClaudeWorkspaceDiagnostic.transferFailure(.mailboxFrameLimit)
                    }
                    guard frame.count <= limits.mailboxBytes - mailboxBytes else {
                        throw NativeClaudeWorkspaceDiagnostic.transferFailure(.mailboxByteLimit)
                    }
                    if full { return (false, nil) }
                }
                metrics.frames += 1
                if let waiter = frameWaiter { frameWaiter = nil; return (true, waiter) }
                frames.append(frame); mailboxBytes += frame.count
                return (true, nil)
            }
            if accepted {
                waiter?.resume(returning: frame)
                return
            }
            // Hold this one bounded frame and let the pipe throttle the child until the consumer catches up.
            try checkProgress()
            usleep(1_000)
        }
    }

    private func joinReader() async {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if readerDone || !started { continuation.resume() }
                else { readerWaiters.append(continuation) }
            }
        }
    }
}
