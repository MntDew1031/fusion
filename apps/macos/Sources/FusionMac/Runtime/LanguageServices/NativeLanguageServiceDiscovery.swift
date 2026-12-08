import Darwin
import Foundation

/// Reads only the system-selected developer directory. Neither project metadata
/// nor an inherited DEVELOPER_DIR can choose executable code for the service.
enum NativeLanguageServiceDiscovery {
    enum Failure: Error, Equatable { case unavailable, invalidOutput }

    static func discover() async throws -> NativeLanguageServiceToolchain.Selection {
        let admission = NativeOwnedReadProcess.Admission(deadline: .now.advanced(by: .seconds(5)))
        // This uncancelled supervisor joins physical ownership even when the
        // caller cancels or the initial bounded cleanup observation times out.
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let work = Task.detached(priority: .userInitiated) {
                let root = try Root()
                var limits = NativeOwnedReadProcess.Limits.production
                limits.stdoutBytes = 4096; limits.stderrBytes = 4096
                let process = try NativeOwnedReadProcess.launch(
                    executable: URL(fileURLWithPath: "/usr/bin/xcode-select"), arguments: ["--print-path"],
                    cwdDescriptor: root.descriptor,
                    environment: ["PATH": "/usr/bin:/bin", "LANG": "C", "LC_ALL": "C"],
                    lifetime: root, admission: admission, limits: limits)
                let outcome = await process.result()
                guard case .settled(let capture) = outcome else {
                    while process.snapshot.cleanup != .settled {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    throw Failure.unavailable
                }
                guard capture.snapshot.termination == .exited, capture.exitCode == 0,
                      capture.snapshot.process == .confirmed, capture.snapshot.stdoutEOF,
                      capture.snapshot.stderrEOF, capture.snapshot.readersClosed,
                      capture.stderr.isEmpty else { throw Failure.unavailable }
                let selected = try decodeDirectory(capture.stdout)
                guard let bytes = realpath(selected.path, nil) else { throw Failure.unavailable }
                defer { free(bytes) }
                guard let canonical = String(validatingUTF8: bytes) else { throw Failure.invalidOutput }
                return try NativeLanguageServiceToolchain.inspect(developerDirectory: URL(fileURLWithPath: canonical))
            }
            let selection = try await work.value
            try Task.checkCancellation()
            return selection
        } onCancel: { admission.cancel() }
    }

    /// Strict bounded process-output parser; parsing itself grants no authority.
    static func decodeDirectory(_ bytes: Data) throws -> URL {
        guard !bytes.isEmpty, bytes.count <= 4096 else {
            throw Failure.invalidOutput
        }
        let pathBytes = bytes.last == 10 ? bytes.dropLast() : bytes[...]
        guard let path = String(data: Data(pathBytes), encoding: .utf8) else { throw Failure.invalidOutput }
        guard path.hasPrefix("/"), !path.contains("\n"), !path.contains("\r"), !path.utf8.contains(0) else {
            throw Failure.invalidOutput
        }
        return URL(fileURLWithPath: path)
    }

    private final class Root: @unchecked Sendable {
        let descriptor: Int32
        init() throws {
            descriptor = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw Failure.unavailable }
        }
        deinit { Darwin.close(descriptor) }
    }
}
