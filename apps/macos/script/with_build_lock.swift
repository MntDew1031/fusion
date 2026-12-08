import Darwin

private let cancellationSignals: [Int32] = [SIGHUP, SIGINT, SIGQUIT, SIGTERM]
private let relayShutdownSignal = SIGUSR1
private let supervisionPollMicroseconds: useconds_t = 10_000
// Ordinary cancellation gets a bounded cooperative drain before escalation.
// SIGKILL cannot be intercepted, so no supervisor can preserve a lock through it.
private let cancellationGracePolls = 300
private let cancellationKillPolls = 300

private func fail(_ message: String, status: Int32) -> Never {
    fputs("Fusion build lock failed: \(message)\n", stderr)
    exit(status)
}

private func addSignals(_ signals: [Int32], to set: inout sigset_t) -> Int32 {
    guard sigemptyset(&set) == 0 else { return errno }
    for signalNumber in signals where sigaddset(&set, signalNumber) != 0 {
        return errno
    }
    return 0
}

private func markCloseOnExec(_ descriptor: Int32) -> Bool {
    let flags = fcntl(descriptor, F_GETFD)
    return flags >= 0 && fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0
}

private func markNonblocking(_ descriptor: Int32) -> Bool {
    let flags = fcntl(descriptor, F_GETFL)
    return flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
}

private struct SignalRelayContext {
    let processGroup: pid_t
    let notificationDescriptor: Int32
    let shutdownDescriptor: Int32
}

private func runSignalRelay(
    _ rawContext: UnsafeMutableRawPointer
) -> UnsafeMutableRawPointer? {
    let context = rawContext.assumingMemoryBound(to: SignalRelayContext.self).pointee
    var waitSet = sigset_t()
    guard addSignals(cancellationSignals + [relayShutdownSignal], to: &waitSet) == 0 else {
        return nil
    }

    while true {
        var signalNumber: Int32 = 0
        let result = sigwait(&waitSet, &signalNumber)
        if result == EINTR { continue }
        if result != 0 { return nil }
        if signalNumber == relayShutdownSignal {
            var shutdownToken: UInt8 = 0
            let tokenCount = withUnsafeMutablePointer(to: &shutdownToken) {
                read(context.shutdownDescriptor, $0, 1)
            }
            if tokenCount == 1 { return nil }
            continue
        }

        var notification = UInt8(truncatingIfNeeded: signalNumber)
        _ = withUnsafePointer(to: &notification) {
            write(context.notificationDescriptor, $0, 1)
        }
        _ = kill(-context.processGroup, signalNumber)
    }
}

private func stopSignalRelay(
    _ relayThread: pthread_t,
    shutdownDescriptor: Int32
) -> Bool {
    var shutdownToken: UInt8 = 1
    var tokenCount: Int = 0
    repeat {
        tokenCount = withUnsafePointer(to: &shutdownToken) {
            write(shutdownDescriptor, $0, 1)
        }
    } while tokenCount == -1 && errno == EINTR
    guard tokenCount == 1,
          pthread_kill(relayThread, relayShutdownSignal) == 0 else {
        return false
    }
    return pthread_join(relayThread, nil) == 0
}

private func processGroupExists(_ processGroup: pid_t) -> Bool {
    if kill(-processGroup, 0) == 0 { return true }
    return errno != ESRCH
}

private func readRelayedSignal(_ descriptor: Int32) -> Int32? {
    var firstSignal: Int32?
    while true {
        var notification: UInt8 = 0
        let count = withUnsafeMutablePointer(to: &notification) {
            read(descriptor, $0, 1)
        }
        if count == 1 {
            let signalNumber = Int32(notification)
            if cancellationSignals.contains(signalNumber), firstSignal == nil {
                firstSignal = signalNumber
            }
            continue
        }
        if count == -1 && errno == EINTR { continue }
        return firstSignal
    }
}

private func propagatedStatus(_ rawStatus: Int32) -> Int32 {
    let terminatingSignal = rawStatus & 0x7f
    if terminatingSignal == 0 { return (rawStatus >> 8) & 0xff }
    return 128 + terminatingSignal
}

guard CommandLine.arguments.count >= 3 else {
    fail("usage: with_build_lock <lock-path> <command> [arguments ...]", status: 64)
}

let lockPath = CommandLine.arguments[1]
let lockDescriptor = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
guard lockDescriptor >= 0 else {
    let errorNumber = errno
    fail("cannot open a real lock file: \(String(cString: strerror(errorNumber)))", status: 65)
}

var descriptorInfo = stat()
guard fstat(lockDescriptor, &descriptorInfo) == 0,
      (descriptorInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
    fail("lock path is not a regular file", status: 65)
}

guard flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0 else {
    let errorNumber = errno
    if errorNumber == EWOULDBLOCK {
        fail("another Fusion build is already running", status: 75)
    }
    fail("cannot acquire lock: \(String(cString: strerror(errorNumber)))", status: 74)
}

var pathInfo = stat()
guard lstat(lockPath, &pathInfo) == 0,
      (pathInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
      pathInfo.st_dev == descriptorInfo.st_dev,
      pathInfo.st_ino == descriptorInfo.st_ino else {
    fail("lock path changed while it was acquired", status: 73)
}

guard markCloseOnExec(lockDescriptor) else {
    fail("cannot make the build lock close on execution", status: 74)
}

guard setenv("FUSION_PACKAGING_BUILD_LOCK_HELD", "1", 1) == 0 else {
    fail("cannot mark the inherited build lock", status: 74)
}

var relaySignalSet = sigset_t()
let signalSetResult = addSignals(
    cancellationSignals + [relayShutdownSignal],
    to: &relaySignalSet
)
guard signalSetResult == 0 else {
    fail("cannot prepare cancellation signals: \(String(cString: strerror(signalSetResult)))", status: 74)
}

var previousSignalMask = sigset_t()
let signalMaskResult = pthread_sigmask(SIG_BLOCK, &relaySignalSet, &previousSignalMask)
guard signalMaskResult == 0 else {
    fail("cannot supervise cancellation signals: \(String(cString: strerror(signalMaskResult)))", status: 74)
}

var relayPipe = [Int32](repeating: -1, count: 2)
guard pipe(&relayPipe) == 0,
      markCloseOnExec(relayPipe[0]),
      markCloseOnExec(relayPipe[1]),
      markNonblocking(relayPipe[0]),
      markNonblocking(relayPipe[1]) else {
    let errorNumber = errno
    fail("cannot prepare cancellation relay: \(String(cString: strerror(errorNumber)))", status: 74)
}
var relayShutdownPipe = [Int32](repeating: -1, count: 2)
guard pipe(&relayShutdownPipe) == 0,
      markCloseOnExec(relayShutdownPipe[0]),
      markCloseOnExec(relayShutdownPipe[1]),
      markNonblocking(relayShutdownPipe[0]),
      markNonblocking(relayShutdownPipe[1]) else {
    let errorNumber = errno
    fail("cannot authenticate cancellation relay shutdown: \(String(cString: strerror(errorNumber)))", status: 74)
}

let commandIndex = 2
var actions: posix_spawn_file_actions_t?
var spawnResult = posix_spawn_file_actions_init(&actions)
guard spawnResult == 0 else {
    fail("cannot prepare protected command: \(String(cString: strerror(spawnResult)))", status: 74)
}
defer { posix_spawn_file_actions_destroy(&actions) }

spawnResult = posix_spawn_file_actions_addclose(&actions, lockDescriptor)
guard spawnResult == 0 else {
    fail("cannot isolate the build lock from the protected command: \(String(cString: strerror(spawnResult)))", status: 74)
}
for descriptor in relayPipe + relayShutdownPipe {
    spawnResult = posix_spawn_file_actions_addclose(&actions, descriptor)
    guard spawnResult == 0 else {
        fail("cannot isolate cancellation supervision: \(String(cString: strerror(spawnResult)))", status: 74)
    }
}

var attributes: posix_spawnattr_t?
spawnResult = posix_spawnattr_init(&attributes)
guard spawnResult == 0 else {
    fail("cannot prepare protected process attributes: \(String(cString: strerror(spawnResult)))", status: 74)
}
defer { posix_spawnattr_destroy(&attributes) }

var childSignalMask = previousSignalMask
for signalNumber in cancellationSignals + [relayShutdownSignal] {
    _ = sigdelset(&childSignalMask, signalNumber)
}
var childDefaultSignals = sigset_t()
let childDefaultResult = addSignals(cancellationSignals, to: &childDefaultSignals)
guard childDefaultResult == 0 else {
    fail("cannot prepare protected cancellation defaults: \(String(cString: strerror(childDefaultResult)))", status: 74)
}

let spawnFlags = Int16(
    POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
)
spawnResult = posix_spawnattr_setflags(&attributes, spawnFlags)
guard spawnResult == 0 else {
    fail("cannot enable protected process isolation: \(String(cString: strerror(spawnResult)))", status: 74)
}
spawnResult = posix_spawnattr_setpgroup(&attributes, 0)
guard spawnResult == 0 else {
    fail("cannot create a protected process group: \(String(cString: strerror(spawnResult)))", status: 74)
}
spawnResult = posix_spawnattr_setsigmask(&attributes, &childSignalMask)
guard spawnResult == 0 else {
    fail("cannot restore protected signal mask: \(String(cString: strerror(spawnResult)))", status: 74)
}
spawnResult = posix_spawnattr_setsigdefault(&attributes, &childDefaultSignals)
guard spawnResult == 0 else {
    fail("cannot restore protected signal defaults: \(String(cString: strerror(spawnResult)))", status: 74)
}

var child: pid_t = 0
spawnResult = posix_spawn(
    &child,
    CommandLine.unsafeArgv[commandIndex],
    &actions,
    &attributes,
    CommandLine.unsafeArgv.advanced(by: commandIndex),
    environ
)
guard spawnResult == 0, child > 0 else {
    fail("cannot execute protected command: \(String(cString: strerror(spawnResult)))", status: 74)
}

private let relayContext = UnsafeMutablePointer<SignalRelayContext>.allocate(capacity: 1)
relayContext.initialize(to: SignalRelayContext(
    processGroup: child,
    notificationDescriptor: relayPipe[1],
    shutdownDescriptor: relayShutdownPipe[0]
))
var relayThread: pthread_t?
let relayThreadResult = pthread_create(
    &relayThread,
    nil,
    runSignalRelay,
    UnsafeMutableRawPointer(relayContext)
)
guard relayThreadResult == 0, let relayThread else {
    _ = kill(-child, SIGKILL)
    var abandonedStatus: Int32 = 0
    while waitpid(child, &abandonedStatus, 0) == -1 && errno == EINTR {}
    relayContext.deinitialize(count: 1)
    relayContext.deallocate()
    fail("cannot start cancellation supervision: \(String(cString: strerror(relayThreadResult)))", status: 74)
}

var childStatus: Int32 = 0
var childReaped = false
var relayedSignal: Int32?
var cancellationPolls = 0
var sentForcedTermination = false

while true {
    if let signalNumber = readRelayedSignal(relayPipe[0]), relayedSignal == nil {
        relayedSignal = signalNumber
    }

    if !childReaped {
        let waitResult = waitpid(child, &childStatus, WNOHANG)
        if waitResult == child {
            childReaped = true
            if let signalNumber = readRelayedSignal(relayPipe[0]), relayedSignal == nil {
                relayedSignal = signalNumber
            }
        } else if waitResult == -1 && errno != EINTR {
            let errorNumber = errno
            _ = stopSignalRelay(
                relayThread,
                shutdownDescriptor: relayShutdownPipe[1]
            )
            relayContext.deinitialize(count: 1)
            relayContext.deallocate()
            fail("cannot wait for protected command: \(String(cString: strerror(errorNumber)))", status: 74)
        }
    }

    // A normal direct-child exit releases the lock even if it intentionally
    // detached background work. A relayed cancellation instead drains the
    // isolated process group before this lock-owning supervisor can exit.
    if childReaped && relayedSignal == nil { break }
    if childReaped && relayedSignal != nil && !processGroupExists(child) { break }

    if relayedSignal != nil {
        cancellationPolls += 1
        if cancellationPolls == cancellationGracePolls {
            _ = kill(-child, SIGKILL)
            sentForcedTermination = true
        } else if cancellationPolls >= cancellationGracePolls + cancellationKillPolls {
            _ = stopSignalRelay(
                relayThread,
                shutdownDescriptor: relayShutdownPipe[1]
            )
            relayContext.deinitialize(count: 1)
            relayContext.deallocate()
            fail("protected process group did not terminate after cancellation", status: 74)
        }
    }

    usleep(supervisionPollMicroseconds)
}

guard stopSignalRelay(
    relayThread,
    shutdownDescriptor: relayShutdownPipe[1]
) else {
    relayContext.deinitialize(count: 1)
    relayContext.deallocate()
    fail("cannot stop cancellation supervision", status: 74)
}
relayContext.deinitialize(count: 1)
relayContext.deallocate()

if sentForcedTermination, let relayedSignal {
    exit(128 + relayedSignal)
}
exit(propagatedStatus(childStatus))
