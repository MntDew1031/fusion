import Darwin
import Foundation

/// Serialized ownership of one original, unreaped process-group leader.
/// This is not a launcher, pipe reader, sandbox or detached-job containment.
/// The caller must immediately adopt its own successful spawn, never a PID
/// obtained by lookup, and retain this owner through confirmed settlement.
/// Unknown ownership remains sticky and cannot authorize later signals.
final class NativeOwnedProcessState: @unchecked Sendable {
    enum SettlementObservation: Sendable, Equatable {
        case pending
        case confirmed
        case ownershipUnknown
    }

    private let lock = NSLock()
    private let pid: pid_t
    private var status: Int32?
    private var stopping = false
    private var observationFailed = false
    private var ownershipUnknown = false
    private let waitForExit: @Sendable (pid_t, UnsafeMutablePointer<siginfo_t>) -> Int32
    private let reap: @Sendable (pid_t, UnsafeMutablePointer<Int32>) -> pid_t
    private let signalGroup: @Sendable (pid_t, Int32) -> Int32
    private let lifetime: (any Sendable)?
    private let listPIDs: @Sendable (UInt32, UInt32, UnsafeMutableRawPointer?, Int32) -> Int32

    /// No throwing or suspension point may separate successful spawn from adoption.
    init(adoptingUnreapedPID pid: pid_t, lifetime: (any Sendable)? = nil,
         waitForExit: @escaping @Sendable (pid_t, UnsafeMutablePointer<siginfo_t>) -> Int32 = { waitid(P_PID, id_t($0), $1, WEXITED | WNOHANG | WNOWAIT) },
         reap: @escaping @Sendable (pid_t, UnsafeMutablePointer<Int32>) -> pid_t = { waitpid($0, $1, WNOHANG) },
         signalGroup: @escaping @Sendable (pid_t, Int32) -> Int32 = { kill(-$0, $1) },
         listPIDs: @escaping @Sendable (UInt32, UInt32, UnsafeMutableRawPointer?, Int32) -> Int32 = { proc_listpids($0, $1, $2, $3) }) {
        precondition(pid > 0)
        self.pid = pid
        self.lifetime = lifetime
        self.waitForExit = waitForExit
        self.reap = reap
        self.signalGroup = signalGroup
        self.listPIDs = listPIDs
    }

    private enum ObservationError: Error { case cleanupIncomplete }

    var isStopping: Bool { lock.withLock { stopping } }
    var hasExited: Bool { lock.withLock { refresh(); return status != nil } }
    var settlementObservation: SettlementObservation {
        lock.withLock {
            refresh()
            if ownershipUnknown { return .ownershipUnknown }
            return status == nil ? .pending : .confirmed
        }
    }
    /// Association is the retained original object, never a replacement lease
    /// or a descriptor that merely happens to have the same numeric value.
    func retainsLifetime<T: AnyObject & Sendable>(_ expected: T) -> Bool {
        (lifetime as? T) === expected
    }
    private func refresh() {
        guard status == nil, !ownershipUnknown else { return }
        var info = siginfo_t()
        let result = waitForExit(pid, &info)
        if result < 0 {
            observationFailed = true
            // EINTR is retryable, but this failed observation cannot authorize
            // a signal. All other wait failures permanently lose ownership.
            if errno != EINTR { ownershipUnknown = true }
            return
        }
        observationFailed = false
        // A suspended exec may produce CLD_STOPPED even with WEXITED.
        guard result == 0, info.si_pid == pid,
              info.si_code == CLD_EXITED || info.si_code == CLD_KILLED || info.si_code == CLD_DUMPED
        else { return }
        // The leader remains reserved while its last helper is drained.
        _ = signalGroup(pid, SIGKILL)
        guard (try? hasLiveGroupMembers()) == false else { return }
        var value: Int32 = 0
        let reaped = reap(pid, &value)
        if reaped == pid { status = value }
        else if reaped < 0 {
            observationFailed = true
            if errno != EINTR { ownershipUnknown = true }
        }
    }
    private func hasLiveGroupMembers() throws -> Bool {
        let needed = listPIDs(UInt32(PROC_PGRP_ONLY), UInt32(pid), nil, 0)
        // libproc returns zero on syscall failure, not just an empty list.
        // Ambiguous, partial or capacity-filling output cannot prove group drain.
        // The leader remains unreaped; a later valid observation may retry.
        guard needed > 0, needed <= 4_194_304,
              needed % Int32(MemoryLayout<pid_t>.size) == 0 else { throw ObservationError.cleanupIncomplete }
        var members = [pid_t](repeating: 0, count: max(256, Int(needed) / MemoryLayout<pid_t>.size + 256))
        let count = members.withUnsafeMutableBytes { listPIDs(UInt32(PROC_PGRP_ONLY), UInt32(pid), $0.baseAddress, Int32($0.count)) }
        guard count > 0, count < members.count * MemoryLayout<pid_t>.size,
              count % Int32(MemoryLayout<pid_t>.size) == 0 else { throw ObservationError.cleanupIncomplete }
        for child in members.prefix(Int(count) / MemoryLayout<pid_t>.size) where child > 0 && child != pid {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            if proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &info, size) != size {
                if kill(child, 0) != 0, errno == ESRCH { continue }
                throw ObservationError.cleanupIncomplete
            }
            if info.pbi_pgid == UInt32(pid), info.pbi_status != UInt32(SZOMB) { return true }
        }
        return false
    }
    func resumeAttestedVendor(_ image: NativeVendorExec.Image, beforeResume: (pid_t) throws -> Void = { _ in }) -> Bool {
        lock.withLock {
            guard image.awaitReplacement(pid: pid, alive: {
                refresh()
                return status == nil && !stopping && !observationFailed && !ownershipUnknown
            }) else { return false }
            do { try beforeResume(pid) } catch { return false }
            return Darwin.kill(pid, SIGCONT) == 0
        }
    }

    func stop() {
        lock.withLock { stopping = true; refresh(); if status == nil, !observationFailed, !ownershipUnknown { _ = signalGroup(pid, SIGTERM) } }
    }
    func killIfRunning() {
        lock.withLock { refresh(); if status == nil, !observationFailed, !ownershipUnknown { _ = signalGroup(pid, SIGKILL) } }
    }
    var exitCode: Int32? {
        lock.withLock {
            refresh()
            guard let status else { return nil }
            return status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        }
    }
}
