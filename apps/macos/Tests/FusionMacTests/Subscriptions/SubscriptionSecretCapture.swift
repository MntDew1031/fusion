import Darwin
import Foundation

/// Captures everything written to this test process's standard error while a
/// fake subscription child runs. A child whose stderr were inherited or relayed
/// would show its synthetic secret here.
enum SubscriptionSecretCapture {
    static func standardError(_ body: () async throws -> Void) async throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-stderr-" + UUID().uuidString)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        fflush(stderr)
        let saved = dup(STDERR_FILENO), replacement = open(file.path, O_WRONLY | O_APPEND)
        guard saved >= 0, replacement >= 0, dup2(replacement, STDERR_FILENO) >= 0 else { throw CocoaError(.fileWriteUnknown) }
        close(replacement)
        let result: Result<Void, Error>
        do { try await body(); result = .success(()) } catch { result = .failure(error) }
        fflush(stderr)
        dup2(saved, STDERR_FILENO); close(saved)
        try result.get()
        return try String(contentsOf: file, encoding: .utf8)
    }
}
