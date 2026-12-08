import Darwin
import Foundation
@testable import FusionMac

/// Builds the checked-in native job-control workload inside a test's private
/// directory. Compiler ownership remains retained until physical settlement.
enum NativeTerminalJobFixture {
    enum Failure: Error {
        case invalidDirectory
        case missingSource
        case compilationFailed(String)
        case cleanupIncomplete
        case invalidExecutable
    }

    private static let owners = CompilerOwnership()

    static func compile(in directory: URL) async throws -> URL {
        guard directory.isFileURL, directory.host == nil || directory.host == "",
              directory.query == nil, directory.fragment == nil,
              directory.path.hasPrefix("/"), !directory.path.contains("\0"),
              directory.path.utf8.count <= 4096 else { throw Failure.invalidDirectory }
        let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.invalidDirectory }
        defer { Darwin.close(descriptor) }

        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = package.appendingPathComponent("TerminalSpike/pty/job.c")
        var sourceMetadata = stat()
        guard lstat(source.path, &sourceMetadata) == 0,
              sourceMetadata.st_mode & S_IFMT == S_IFREG else { throw Failure.missingSource }
        let executable = directory.appendingPathComponent("fusion-terminal-native-job-\(UUID().uuidString)")
        var existing = stat()
        guard lstat(executable.path, &existing) != 0, errno == ENOENT else { throw Failure.invalidExecutable }

        let process = try NativeOwnedReadProcess.launch(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["clang", "-Wall", "-Wextra", "-Werror", source.path, "-o", executable.path],
            cwdDescriptor: descriptor,
            environment: [
                "PATH": "/usr/bin:/bin",
                "HOME": directory.path,
                "CFFIXED_USER_HOME": directory.path,
                "TMPDIR": directory.path + "/",
                "LANG": "C",
                "LC_ALL": "C"
            ],
            lifetime: CompilerLifetime(directory: directory),
            admission: .init(deadline: .now.advanced(by: .seconds(30))),
            limits: .init(stdoutBytes: 4 * 1024, stderrBytes: 32 * 1024, cleanupTimeout: .seconds(5)))
        owners.retain(process)
        defer { owners.releaseIfSettled(process) }
        guard case .settled(let capture) = await process.result() else { throw Failure.cleanupIncomplete }
        guard capture.snapshot.termination == .exited, capture.exitCode == 0,
              capture.snapshot.process == .confirmed,
              capture.snapshot.stdoutEOF, capture.snapshot.stderrEOF, capture.snapshot.readersClosed,
              capture.stdout.isEmpty, capture.stderr.isEmpty else {
            throw Failure.compilationFailed(String(decoding: capture.stderr, as: UTF8.self))
        }
        var outputMetadata = stat()
        guard lstat(executable.path, &outputMetadata) == 0,
              outputMetadata.st_mode & S_IFMT == S_IFREG,
              outputMetadata.st_uid == getuid(), outputMetadata.st_mode & 0o111 != 0 else {
            throw Failure.invalidExecutable
        }
        return executable
    }

    static func shellCommand(executable: URL, arguments: [String] = []) -> String {
        ([executable.path] + arguments).map(shellQuote).joined(separator: " ")
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

private final class CompilerLifetime: @unchecked Sendable {
    let directory: URL
    init(directory: URL) { self.directory = directory }
}

private final class CompilerOwnership: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [ObjectIdentifier: NativeOwnedReadProcess] = [:]

    func retain(_ process: NativeOwnedReadProcess) {
        lock.withLock {
            processes = processes.filter { $0.value.snapshot.cleanup != .settled }
            processes[ObjectIdentifier(process)] = process
        }
    }

    func releaseIfSettled(_ process: NativeOwnedReadProcess) {
        lock.withLock {
            guard process.snapshot.cleanup == .settled else { return }
            processes.removeValue(forKey: ObjectIdentifier(process))
        }
    }
}
