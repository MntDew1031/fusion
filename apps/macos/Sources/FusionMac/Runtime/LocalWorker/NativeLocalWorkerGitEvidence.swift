import CryptoKit
import FusionCore
import Foundation

/// Captures one final, reviewable Git observation from an already-retained
/// Local Worker checkout. Command authority comes only from the prepared
/// `NativeLocalWorkerGitSandbox.Description`; no executable, argv, repository,
/// branch, environment, or command text is accepted from a model or task row.
actor NativeLocalWorkerGitEvidence {
    static let maximumHeadBytes = 128
    static let maximumStatusBytes = GitStatusParser.maximumBytes
    static let maximumDiffBytes = 1_048_576
    static let maximumStderrBytes = 32_768

    enum Failure: Error, Equatable, Sendable {
        case cancelled
        case timedOut
        case checkoutUnavailable
        case gitExecutionFailed
        case malformedGitEvidence
        case cleanupIncomplete
    }

    struct Evidence: Equatable, Sendable {
        let head: String
        let status: GitStatusSnapshot
        /// Exact bounded bytes accepted by `GitStatusParser`.
        let statusBytes: Data
        /// Exact bounded bytes emitted by the fixed no-textconv review diff.
        let diff: Data
        /// Domain-separated SHA-256 over length-framed status and diff bytes.
        let digest: String
    }

    enum Outcome: Sendable {
        case captured(Evidence)
        case failed(Failure)
        /// The original child still owns the checkout lifetime. Callers must
        /// retain this operation and must not retry, replace, or delete it.
        case cleanupIncomplete(Failure)
    }

    /// A narrow process seam for deterministic settlement tests. Production
    /// always uses `productionLauncher`, which launches the prepared sandbox
    /// invocation at `cwdDescriptor` and has no generic command entry point.
    struct LaunchRequest: Sendable {
        let executable: URL
        let arguments: [String]
        let environment: [String: String]
        let cwdDescriptor: Int32
        let deadline: ContinuousClock.Instant
        let stdoutLimit: Int
    }

    struct ProcessCapture: Sendable {
        let completedNormally: Bool
        let cleanupSettled: Bool
        let ownershipConfirmed: Bool
        let exitCode: Int32?
        let stdoutEOF: Bool
        let stderrEOF: Bool
        let readersClosed: Bool
        let stdout: Data
        let stderr: Data
        let observedStdoutBytes: UInt64
        let observedStderrBytes: UInt64
    }

    enum ProcessOutcome: Sendable {
        case settled(ProcessCapture)
        case incomplete(ProcessCapture)
    }

    struct RunningProcess: @unchecked Sendable {
        let result: @Sendable () async -> ProcessOutcome
        let cancel: @Sendable () -> Void
        let isSettled: @Sendable () -> Bool
    }

    typealias Launcher = @Sendable (LaunchRequest, NativeLocalWorkerGitEvidence) throws -> RunningProcess

    private let sandbox: NativeLocalWorkerGitSandbox.Description
    private let checkout: NativeLocalWorkerPrivateCheckout
    private let deadline: ContinuousClock.Instant
    private let launcher: Launcher
    private var cancelled = false
    private var process: RunningProcess?
    private var sharedResult: Task<Outcome, Never>?
    private var stage = "not-started"

    var diagnosticStage: String { stage }

    init(
        sandbox: NativeLocalWorkerGitSandbox.Description,
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(30))
    ) {
        self.sandbox = sandbox
        checkout = sandbox.checkout
        self.deadline = deadline
        self.launcher = Self.productionLauncher
    }

    init(
        sandbox: NativeLocalWorkerGitSandbox.Description,
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(30)),
        launcher: @escaping Launcher
    ) {
        self.sandbox = sandbox
        checkout = sandbox.checkout
        self.deadline = deadline
        self.launcher = launcher
    }

    func result() async -> Outcome {
        if Task.isCancelled { cancel() }
        let shared: Task<Outcome, Never>
        if let sharedResult {
            shared = sharedResult
        } else {
            let created = Task { [self] in await run() }
            sharedResult = created
            shared = created
        }
        return await withTaskCancellationHandler(operation: {
            await shared.value
        }, onCancel: {
            Task { await self.cancel() }
        })
    }

    func cancel() {
        cancelled = true
        process?.cancel()
    }

    /// A false result means an original child still retains this operation and
    /// exact checkout. It is never permission to retry or clean by pathname.
    func drain() async -> Bool {
        cancel()
        _ = await result()
        return process?.isSettled() ?? true
    }

    private func run() async -> Outcome {
        do {
            advance("capture-head")
            let head = try Self.parseGitOID(try await execute(.head, stdoutLimit: Self.maximumHeadBytes))

            advance("capture-status")
            let statusBytes = try await execute(.status, stdoutLimit: Self.maximumStatusBytes)
            let status: GitStatusSnapshot
            do {
                status = try GitStatusParser.parse(statusBytes)
            } catch {
                throw Failure.malformedGitEvidence
            }
            guard case .commit(let statusHead) = status.head,
                  statusHead == head,
                  status.branch == Data(NativeLocalWorkerTaskSnapshot.branchName(for: checkout.snapshot.taskID).utf8) else {
                throw Failure.malformedGitEvidence
            }

            advance("capture-diff")
            let diff = try await execute(.diff, stdoutLimit: Self.maximumDiffBytes)
            try check()
            try checkout.validate()

            advance("captured")
            return .captured(.init(
                head: head,
                status: status,
                statusBytes: statusBytes,
                diff: diff,
                digest: Self.evidenceDigest(status: statusBytes, diff: diff)
            ))
        } catch let failure as Failure {
            if failure == .cleanupIncomplete {
                return .cleanupIncomplete(failure)
            }
            return .failed(failure)
        } catch let failure as NativeOwnedReadProcess.LaunchError {
            switch failure {
            case .cancelled: return .failed(.cancelled)
            case .timedOut: return .failed(.timedOut)
            default: return .failed(.gitExecutionFailed)
            }
        } catch {
            if error is NativeLocalWorkerPrivateCheckout.Failure ||
                error is NativeLocalWorkerGitSandbox.Failure {
                return .failed(.checkoutUnavailable)
            }
            return .failed(.gitExecutionFailed)
        }
    }

    private func execute(
        _ command: NativeLocalWorkerGitSandbox.Command,
        stdoutLimit: Int
    ) async throws -> Data {
        try check()
        try checkout.validate()
        let invocation = try sandbox.invocation(for: command)
        let running = try launcher(.init(
            executable: invocation.executable,
            arguments: invocation.arguments,
            environment: invocation.environment,
            cwdDescriptor: checkout.descriptor,
            deadline: deadline,
            stdoutLimit: stdoutLimit
        ), self)
        process = running
        let outcome = await running.result()
        let capture: ProcessCapture
        switch outcome {
        case .settled(let value):
            capture = value
            process = nil
        case .incomplete:
            // Keep the original handle and checkout owner attached. The child
            // supervisor continues toward physical settlement without a retry.
            throw Failure.cleanupIncomplete
        }

        try check()
        try invocation.revalidateAfterExecution()
        guard capture.completedNormally,
              capture.cleanupSettled,
              capture.ownershipConfirmed,
              capture.exitCode == 0,
              capture.stdoutEOF,
              capture.stderrEOF,
              capture.readersClosed,
              capture.stderr.isEmpty,
              capture.stdout.count <= stdoutLimit,
              capture.stderr.count <= Self.maximumStderrBytes,
              capture.observedStdoutBytes == UInt64(capture.stdout.count),
              capture.observedStderrBytes == UInt64(capture.stderr.count) else {
            throw Failure.gitExecutionFailed
        }
        return capture.stdout
    }

    private func check() throws {
        if cancelled || Task.isCancelled { throw Failure.cancelled }
        if ContinuousClock.now >= deadline { throw Failure.timedOut }
    }

    private func advance(_ value: String) { stage = value }

    static func evidenceDigest(status: Data, diff: Data) -> String {
        var bytes = Data("fusion.local-worker.git-evidence-v1\0".utf8)
        appendLength(status.count, to: &bytes)
        bytes.append(status)
        appendLength(diff.count, to: &bytes)
        bytes.append(diff)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func appendLength(_ count: Int, to bytes: inout Data) {
        var value = UInt64(count).bigEndian
        withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) }
    }

    private static func parseGitOID(_ bytes: Data) throws -> String {
        guard bytes.count <= maximumHeadBytes,
              let value = String(data: bytes, encoding: .utf8),
              value.last == "\n", !value.contains("\r"),
              !value.dropLast().contains("\n") else {
            throw Failure.malformedGitEvidence
        }
        let oid = String(value.dropLast())
        guard (oid.utf8.count == 40 || oid.utf8.count == 64),
              oid.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (97...102).contains(byte)
              }) else {
            throw Failure.malformedGitEvidence
        }
        return oid
    }

    private static let productionLauncher: Launcher = { request, owner in
        let child = try NativeOwnedReadProcess.launch(
            executable: request.executable,
            arguments: request.arguments,
            cwdDescriptor: request.cwdDescriptor,
            environment: request.environment,
            lifetime: owner,
            admission: .init(deadline: request.deadline),
            limits: .init(
                stdoutBytes: request.stdoutLimit,
                stderrBytes: maximumStderrBytes,
                cleanupTimeout: .seconds(5)
            )
        )
        return .init(
            result: {
                func convert(_ capture: NativeOwnedReadProcess.Capture) -> ProcessCapture {
                    .init(
                        completedNormally: capture.snapshot.termination == .exited,
                        cleanupSettled: capture.snapshot.cleanup == .settled,
                        ownershipConfirmed: capture.snapshot.process == .confirmed,
                        exitCode: capture.exitCode,
                        stdoutEOF: capture.snapshot.stdoutEOF,
                        stderrEOF: capture.snapshot.stderrEOF,
                        readersClosed: capture.snapshot.readersClosed,
                        stdout: capture.stdout,
                        stderr: capture.stderr,
                        observedStdoutBytes: capture.snapshot.observedStdoutBytes,
                        observedStderrBytes: capture.snapshot.observedStderrBytes
                    )
                }
                switch await child.result() {
                case .settled(let capture): return .settled(convert(capture))
                case .incomplete(let capture): return .incomplete(convert(capture))
                }
            },
            cancel: { child.cancel() },
            isSettled: { child.snapshot.cleanup == .settled }
        )
    }
}
