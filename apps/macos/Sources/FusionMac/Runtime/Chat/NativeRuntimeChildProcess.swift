import Darwin
import Foundation

/// Direct-child observations only. A lost waitpid result disables signalling,
/// but does not prove the child exited or authorize release of its owner.
enum NativeRuntimeChildExitObservation: Sendable, Equatable {
    case running
    case exited(Int32)
    case signalled(Int32)
    case ownershipUnknown(Int32)

    var exitCode: Int32? {
        switch self {
        case .exited(let code): code
        case .signalled(let signal): 128 + signal
        case .running, .ownershipUnknown: nil
        }
    }
}

/// Adopt only a PID returned by this supervisor's own successful posix_spawn.
/// Observation and signalling serialize so a reaped or lost PID is never used
/// again. This owner makes no claim about descendants or process groups.
final class NativeRuntimeChildProcess: @unchecked Sendable {
    typealias WaitForChild = @Sendable (pid_t, UnsafeMutablePointer<Int32>, Int32) -> pid_t
    typealias SignalChild = @Sendable (pid_t, Int32) -> Int32

    let processIdentifier: pid_t
    private let lock = NSLock()
    private let waitForChild: WaitForChild
    private let signalChild: SignalChild
    private var observation: NativeRuntimeChildExitObservation = .running

    init(processIdentifier: pid_t,
         waitForChild: @escaping WaitForChild = { Darwin.waitpid($0, $1, $2) },
         signalChild: @escaping SignalChild = { Darwin.kill($0, $1) }) {
        precondition(processIdentifier > 0)
        self.processIdentifier = processIdentifier
        self.waitForChild = waitForChild
        self.signalChild = signalChild
    }

    var exitObservation: NativeRuntimeChildExitObservation {
        lock.withLock {
            _ = refreshLocked()
            return observation
        }
    }

    /// The retained exit observer calls this independently of bounded UI waits.
    /// Cancelling a UI waiter must not discard the only child-reaping owner.
    func waitForExit() -> NativeRuntimeChildExitObservation {
        while true {
            let value = exitObservation
            guard value == .running else { return value }
            Darwin.usleep(5_000)
        }
    }

    func send(_ signal: Int32) {
        lock.withLock {
            // EINTR is retryable, but a failed observation cannot authorize a
            // signal during this attempt. Permanent loss is sticky.
            guard refreshLocked(), observation == .running else { return }
            _ = signalChild(processIdentifier, signal)
        }
    }

    @discardableResult
    private func refreshLocked() -> Bool {
        guard observation == .running else { return true }
        var status: Int32 = 0
        let result = waitForChild(processIdentifier, &status, WNOHANG)
        let error = errno
        if result == processIdentifier {
            let signal = status & 0x7f
            if signal == 0 { observation = .exited((status >> 8) & 0xff) }
            else if signal != 0x7f { observation = .signalled(signal) }
            return true
        }
        if result < 0 {
            if error != EINTR { observation = .ownershipUnknown(error) }
            return false
        }
        return true
    }
}
