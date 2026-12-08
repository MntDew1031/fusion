import Darwin
import Foundation
import XCTest

/// Direct, file-backed child lifecycle for the three archive evidence fixtures.
/// Reaps before returning/throwing so fixture teardown never races its child.
func runArchiveEvidenceChild(
    executable: String, arguments: [String], environment: [String: String],
    log: FileHandle, timeout: TimeInterval
) async throws -> Int32 {
    guard timeout.isFinite, timeout > 0, log.fileDescriptor > STDERR_FILENO else { throw POSIXError(.EINVAL) }
    try Task.checkCancellation()
    let environmentStrings = try environment.keys.sorted().map { key -> String in
        guard !key.contains("="), !key.utf8.contains(0),
              let value = environment[key], !value.utf8.contains(0) else {
            throw POSIXError(.EINVAL)
        }
        return "\(key)=\(value)"
    }
    var attributes: posix_spawnattr_t?
    try spawnCheck(Darwin.posix_spawnattr_init(&attributes))
    defer { _ = Darwin.posix_spawnattr_destroy(&attributes) }
    try spawnCheck(Darwin.posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)))
    var actions: posix_spawn_file_actions_t?
    try spawnCheck(Darwin.posix_spawn_file_actions_init(&actions))
    defer { _ = Darwin.posix_spawn_file_actions_destroy(&actions) }
    try spawnCheck("/dev/null".withCString {
        Darwin.posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, $0, O_RDONLY, 0)
    })
    try spawnCheck(Darwin.posix_spawn_file_actions_adddup2(&actions, log.fileDescriptor, STDOUT_FILENO))
    try spawnCheck(Darwin.posix_spawn_file_actions_adddup2(&actions, log.fileDescriptor, STDERR_FILENO))
    try spawnCheck(Darwin.posix_spawn_file_actions_addclose(&actions, log.fileDescriptor))
    var pid: pid_t = 0
    try spawnCheck(try withCStringArray([executable] + arguments) { argv in
        try withCStringArray(environmentStrings) { envp in
            executable.withCString { Darwin.posix_spawn(&pid, $0, &actions, &attributes, argv, envp) }
        }
    })
    // One owner reaps this exact child. Foundation waitUntilExit can stall
    // on its run loop after isRunning becomes false in an async XCTest.
    var ownsChild = true
    defer {
        if ownsChild {
            _ = Darwin.kill(pid, SIGKILL)
            var status: Int32 = 0
            var waited: pid_t
            repeat { waited = Darwin.waitpid(pid, &status, 0) } while waited < 0 && errno == EINTR
            XCTAssertEqual(waited, pid, "archive-budget child cleanup failed (errno \(errno))")
        }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    var status: Int32 = 0
    while true {
        let waited = Darwin.waitpid(pid, &status, WNOHANG)
        if waited == pid {
            ownsChild = false
            break
        }
        if waited < 0 {
            let code = errno
            if code == EINTR { continue }
            // ECHILD loses ownership: report failure, never signal a PID
            // that may since have been reused by another process.
            if code == ECHILD { ownsChild = false }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        guard ProcessInfo.processInfo.systemUptime < deadline else {
            throw POSIXError(.ETIMEDOUT)
        }
        // Cancellation also runs exact-child kill/reap before fixture removal.
        try await Task.sleep(for: .milliseconds(20))
    }
    return status
}

private func spawnCheck(_ value: Int32) throws {
    guard value == 0 else { throw POSIXError(POSIXErrorCode(rawValue: value) ?? .EIO) }
}

private func withCStringArray<T>(
    _ strings: [String],
    _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> T
) throws -> T {
    var pointers = [UnsafeMutablePointer<CChar>?]()
    pointers.reserveCapacity(strings.count + 1)
    defer { pointers.forEach { if let pointer = $0 { Darwin.free(pointer) } } }
    for string in strings {
        guard !string.utf8.contains(0), let pointer = string.withCString({ Darwin.strdup($0) }) else {
            throw POSIXError(.ENOMEM)
        }
        pointers.append(pointer)
    }
    pointers.append(nil)
    return try pointers.withUnsafeMutableBufferPointer { buffer in
        guard let base = buffer.baseAddress else { throw POSIXError(.ENOMEM) }
        return try body(base)
    }
}
